#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>

"""Headless Debian GNU/Hurd driver: prepare a scriptable CI copy of
the preinstalled disk image, run it under QEMU, drive the serial
console, and run a script inside the guest.

The preinstalled Debian GNU/Hurd disk image (from
https://cdimage.debian.org/cdimage/ports/) is designed to be used
with a graphical console.  This tool turns it into a fully
headless, scriptable machine - WITHOUT building a custom GRUB:

    1. a private copy of the image is prepared once (and cached):
       the ext2 root partition is fsck'ed and its own grub.cfg is
       patched to boot GNU Mach with console=com0.  The kernel, the
       boot script AND the getty (inittab runs "getty 38400
       console") then all use the serial line.

       We deliberately boot the image's own GRUB.  A custom El
       Torito GRUB built by grub-mkimage reliably breaks this
       image: GNU Mach starts, loads every module, then freezes
       forever right after "start pci-arbiter: " (the CPU falls
       back to the kernel idle loop, the first Hurd server never
       resumes the next one).  The very same image boots fine from
       its on-disk GRUB - so we patch that one instead.

    2. this driver logs in as root over the raw serial UNIX socket
       (the preinstalled image ships with no root password) and
       feeds it a script.

    SECURITY NOTE: while a VM runs, its serial line is a root shell on
    a UNIX socket in the host temp dir (unique per run, sticky dir).
    By DEFAULT a fresh RANDOM root password is set on the CI copy for
    every run, so the serial login (and any other root login) is
    authenticated - the password is never printed and never taken
    from argv.  A PASSWORDLESS root account can still be requested
    explicitly with --no-root-pass (then any local process that can
    reach the socket path gets a root shell): never expose it, and
    prefer --ssh-key for access.

Usage:
    hurd_vm.py <image>                  # boot to a login prompt
    hurd_vm.py <image> <script.sh>      # boot, then run the script
    options: --ram 2G   guest memory (default 1G)
             --fresh    rebuild the CI copy even if cached
             --keep     keep the VM alive after the script (QEMU is
                                   started in its own session, so it also
                                   survives the driver and the terminal;
                                   the guest sshd is started before exit)
             --ssh-key FILE
                                   authorize FILE (*.pub) for root SSH
                                   logins on the CI copy; the host then
                                   connects with:
                                   ssh -i <private key> -p 2222 root@127.0.0.1
             --root-pass            use the image's root password
                                   (only needed for custom images); the
                                   password is NEVER taken from argv
                                   (visible in `ps`): set the env var
                                   HURD_VM_ROOT_PASS, or point
                                   HURD_VM_ROOT_PASS_FILE at a 0600
                                   file containing it
             --set-root-pass        set root's password on the CI copy
                                   (hash in /etc/shadow, sshd configured
                                   for root password logins) from the
                                   same HURD_VM_ROOT_PASS /
                                   HURD_VM_ROOT_PASS_FILE source; the
                                   driver then logs in with it over the
                                   serial line
             --no-root-pass         EXPLICIT opt-in to a passwordless
                                   root account on the CI copy (legacy
                                   behaviour, INSECURE: the serial unix
                                   socket is then an unauthenticated root
                                   shell).  Without this flag, a random
                                   per-run root password is used.

The script runs as root inside the guest; its output arrives on the
serial line (captured in serial.log and echoed here).  The guest
gets user-mode networking (10.0.2.0/24, DNS 10.0.2.3) and a 2222
host forward to its SSH port.  The prepared CI copy is kept between
runs (named <image>.ci.img next to this file): packages installed
by earlier scripts stay installed; pass --fresh to rebuild it.

Environment variables:
    HURD_VM_SSH_PORT  host port forwarded to guest 22 (default 2222)
    HURD_VM_SSH_BIND  host address the forward binds to (default
                      127.0.0.1; set your LAN IP, e.g. 192.168.1.50, to
                      let other machines on the LAN reach the VM --
                      root SSH is then exposed to that network, so use
                      --ssh-key and keep the root password strong)
    HURD_VM_NET       slirp subnet, e.g. 192.168.1.0/24 (default
                      10.0.2.0/24): the guest gets <net>.15 (pinned via
                      dhcpstart), gateway <net>.2, DNS <net>.3
    HURD_VM_TAP       tap interface name for bridged networking: the
                      guest then has a REAL LAN address and is reachable
                      directly at it (ssh root@<guest-ip>, no hostfwd).
                      Create the tap first:
                        sudo ip tuntap add dev hurdvm0 mode tap user $USER
                        sudo ip link set hurdvm0 up
                      and enslave it to your LAN bridge if any
    HURD_VM_GW        override the gateway exported to the guest
                      (bridged mode: the real LAN gateway)
    HURD_VM_DNS       override the DNS exported to the guest

Requires on the host: qemu-system-x86 (KVM used when /dev/kvm is
available), e2fsprogs (e2fsck, debugfs), python3.  The guest is
given 1 GB of RAM by default: it boots fine with that, and on a
memory-tight host a bigger allocation kills the guest silently
before even SeaBIOS runs.
"""

import argparse
import fcntl
import hashlib
import ipaddress
import os
import re
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager

HERE = os.path.dirname(os.path.abspath(__file__))

# ------------------------------------------------------------------
# Parameters.
#
# The image itself is described by its own GRUB configuration, so no
# kernel name or UUID is needed here: the patch below simply appends
# the serial console argument to every GNU Mach multiboot line.
IMAGE_URL = ("https://cdimage.debian.org/cdimage/ports/latest/"
             "hurd-amd64/debian-hurd-amd64-20260314.img.tar.xz")

CONSOLE_ARG = "console=com0"     # serial kernel console (COM1)

TIMEOUT_LOGIN = 900       # seconds until the login prompt
TIMEOUT_SCRIPT = 3600     # seconds for the whole guest script

# Prepared copy of the image.  Set HURD_VM_CI_IMAGE to boot a
# private one instead of the shared default — two drivers may run
# concurrently, each on its own copy (mind the RAM: 1 GB each).
CI_IMAGE = os.environ.get("HURD_VM_CI_IMAGE",
                          os.path.join(HERE, "debian-hurd-ci.img"))


def validate_ci_image_path():
    """CI_IMAGE (from the HURD_VM_CI_IMAGE env var) is interpolated into
    debugfs -f command files, dd arguments and lock/marker file names:
    reject anything outside a safe charset so a hostile value cannot
    inject extra debugfs commands (e.g. a newline) or break quoting."""
    if not re.fullmatch(r"[A-Za-z0-9._/@+=-]+", CI_IMAGE):
        sys.exit(f"[vm] FAIL: HURD_VM_CI_IMAGE={CI_IMAGE!r} contains unsafe "
                 "characters (allowed: A-Za-z0-9 . _ / @ + = -)")


@contextmanager
def ci_image_lock():
    """Exclusive lock (one shared lockfile) around EVERY in-place
    mutation of the CI image: dd extract/write-back, the /etc/shadow
    patch, and the .ready marker writes.  Two drivers (or a driver and
    the watchdog) must never interleave those writes on the shared
    copy.  Blocking: a concurrent driver waits, then reuses the
    freshly prepared copy."""
    lock_path = CI_IMAGE + ".lock"
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
SERIAL_LOG = os.environ.get("HURD_VM_SERIAL_LOG",
                            os.path.join(HERE, "serial.log"))
QEMU_LOG = os.environ.get("HURD_VM_QEMU_LOG",
                          os.path.join(HERE, "qemu.log"))

# ------------------------------------------------------------------
# Small host-tool helpers.


def find_tool(name):
    """Locate a host binary, looking in /usr/sbin and /sbin too
    (e2fsprogs lives there and is not always in PATH)."""
    candidates = ([shutil.which(name)] if shutil.which(name) else []) \
        + [os.path.join(d, name) for d in ("/usr/sbin", "/sbin")]
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    sys.exit(f"[vm] FAIL: required tool not found: {name} "
             f"(Debian: apt install e2fsprogs)")


def sha512_crypt(password):
    """SHA-512 crypt hash ($6$...) of PASSWORD for /etc/shadow: via
    the host openssl (the password is fed on stdin, never on the
    command line), falling back to Python's crypt module."""
    openssl = shutil.which("openssl")
    if openssl:
        salt = secrets.token_hex(8)
        r = subprocess.run([openssl, "passwd", "-6", "-salt", salt,
                            "-stdin"], input=password,
                           capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.startswith("$6$"):
            return r.stdout.strip()
    try:
        import crypt
        return crypt.crypt(password, crypt.mksalt(crypt.METHOD_SHA512))
    except ImportError:
        sys.exit("[vm] FAIL: no way to hash the password: need openssl "
                 "or Python's crypt module")


def replace_fs_file(debugfs, part, fs_path, content, needle):
    """Replace the file FS_PATH inside the ext2 image PART with
    CONTENT, then verify by reading it back: debugfs always exits 0,
    even when a command failed (rm + write, since "write" refuses to
    overwrite an existing file)."""
    local = part + ".file"
    with open(local, "w") as f:
        f.write(content)
    d, base = fs_path.rsplit("/", 1)
    cmds = part + ".cmds"
    with open(cmds, "w") as f:
        f.write(f"cd {d}\nrm {base}\nwrite {local} {base}\n")
    subprocess.run([debugfs, "-w", "-f", cmds, part],
                   check=True, capture_output=True)
    r = subprocess.run([debugfs, "-R", f"cat {fs_path}", part],
                       capture_output=True, text=True)
    for tmp in (local, cmds):
        os.unlink(tmp)
    if needle not in r.stdout:
        sys.exit(f"[vm] FAIL: the {fs_path} patch did not land in the "
                 f"image\n" + r.stdout[-2000:])


# ------------------------------------------------------------------
# Preparing the CI copy of the image.


def root_partition(image):
    """Return (start_lba, sectors) of the largest Linux (0x83)
    partition of an MBR-partitioned disk image: the Hurd root."""
    with open(image, "rb") as f:
        mbr = f.read(512)
    if len(mbr) < 512 or mbr[510:512] != b"\x55\xaa":
        sys.exit("[vm] FAIL: no MBR signature in the image")
    best = None
    for i in range(4):
        entry = mbr[446 + 16 * i: 446 + 16 * (i + 1)]
        if entry[4] == 0x83:                      # Linux filesystem
            lba, size = struct.unpack("<II", entry[8:16])
            if best is None or size > best[1]:
                best = (lba, size)
    if best is None:
        sys.exit("[vm] FAIL: no Linux partition in the image")
    # Bounds check BEFORE any dd: a crafted image must not make the
    # partition extract / dd-back extend or corrupt the copy beyond
    # the real image size.
    lba, sectors = best
    size = os.path.getsize(image)
    if sectors == 0 or (lba + sectors) * 512 > size:
        sys.exit(f"[vm] FAIL: root partition (lba={lba}, sectors={sectors}) "
                 f"extends beyond the image size ({size} bytes)")
    return best


def patch_grub_cfg(text):
    """Append the serial console argument to every GNU Mach
    multiboot line of a grub.cfg (idempotent)."""
    out = []
    patched = 0
    for line in text.splitlines(keepends=True):
        stripped = line.strip()
        if (stripped.startswith("multiboot") and "gnumach" in line
                and CONSOLE_ARG not in line):
            line = line.rstrip() + " " + CONSOLE_ARG + "\n"
            patched += 1
        out.append(line)
    return "".join(out), patched


def refresh_root_password(disk, password):
    """Re-set root's password hash on an ALREADY prepared CI copy.

    Used for the per-run random password: the image cache is keyed
    WITHOUT that password (it changes every run), so the copy itself is
    cached but its /etc/shadow is patched in place before each boot.
    """
    e2fsck = find_tool("e2fsck")
    debugfs = find_tool("debugfs")
    lba, sectors = root_partition(disk)
    part = disk + ".part"
    subprocess.run(["dd", f"if={disk}", f"of={part}", "bs=512",
                    f"skip={lba}", f"count={sectors}", "status=none"],
                   check=True)
    r = subprocess.run([e2fsck, "-fy", part], capture_output=True, text=True)
    if r.returncode >= 4:        # 1-3 = fixed, >=4 = unfixable
        os.unlink(part)
        sys.exit("[vm] FAIL: e2fsck could not repair the root "
                 "filesystem:\n" + r.stdout[-2000:])
    shadow_path = part + ".shadow"
    try:
        subprocess.run([debugfs, "-R", "dump /etc/shadow " + shadow_path,
                        part], check=True, capture_output=True)
        # the dump holds password hashes: user-only, and removed on
        # EVERY exit path (success, sys.exit, exception)
        os.chmod(shadow_path, 0o600)
        with open(shadow_path) as f:
            shadow = f.read()
        field = sha512_crypt(password)
        new_shadow, n = re.subn(r"(?m)^root:[^:]*:",
                                lambda m: "root:" + field + ":",
                                shadow, count=1)
        if n == 1 and new_shadow != shadow:
            replace_fs_file(debugfs, part, "/etc/shadow", new_shadow,
                            "root:" + field + ":")
    finally:
        try:
            os.unlink(shadow_path)
        except OSError:
            pass
    subprocess.run(["dd", f"if={part}", f"of={disk}", "bs=512",
                    f"seek={lba}", "conv=notrunc", "status=none"],
                   check=True)
    os.unlink(part)


def prepare_ci_image(src, fresh=False, root_pass=None, ssh_key=None,
                     tag_override=None):
    """Create (or reuse) the bootable CI copy of the image.

    The marker file besides the copy holds two lines: the source
    fingerprint, and "clean" or "dirty" - whether the copy was shut
    down properly.  A dirty copy is fsck'ed again before use: an
    unclean shutdown (a killed VM, a crashed driver) leaves the
    root filesystem inconsistent, and the guest would drop to an
    fsck maintenance shell instead of the login prompt.

    With root_pass set, root's password hash in /etc/shadow is set
    to that password instead of being cleared, and sshd is allowed
    root password logins; the marker fingerprint then includes a
    hash of the password, so changing it rebuilds the copy.

    With ssh_key set, that public key is installed as
    /root/.ssh/authorized_keys for root key logins; the marker
    fingerprint then also includes a hash of the key, so changing
    either rebuilds the copy.
    """
    marker = CI_IMAGE + ".ready"
    src_stat = os.stat(src)
    # tag_override: a STABLE cache tag for the per-run random password
    # (hashing it would rebuild the multi-GB copy on every run; the
    # shadow is re-patched per run by refresh_root_password instead).
    tag = tag_override if tag_override is not None else \
        ("nopass" if root_pass is None else
         "pass-" + hashlib.sha256(root_pass.encode()).hexdigest()[:12])
    if ssh_key is not None:
        with open(ssh_key, "rb") as f:
            tag += "-key-" + hashlib.sha256(f.read()).hexdigest()[:12]
    fingerprint = f"{os.path.getsize(src)}:{int(src_stat.st_mtime)}:{tag}"
    e2fsck = find_tool("e2fsck")
    debugfs = find_tool("debugfs")
    lba, sectors = root_partition(src)

    def state_of_marker():
        try:
            with open(marker) as f:
                lines = f.read().split()
            return lines[0], (lines[1] if len(lines) > 1 else "dirty")
        except OSError:
            return None, "dirty"

    def write_marker(state):
        with open(marker, "w") as f:
            f.write(fingerprint + " " + state + "\n")

    def fsck_copy():
        """Repair the root filesystem of the CI copy in place."""
        part = CI_IMAGE + ".part"
        subprocess.run(["dd", f"if={CI_IMAGE}", f"of={part}",
                        "bs=512", f"skip={lba}", f"count={sectors}",
                        "status=none"], check=True)
        r = subprocess.run([e2fsck, "-fy", part],
                           capture_output=True, text=True)
        if r.returncode >= 4:        # 1-3 = fixed, >=4 = unfixable
            os.unlink(part)
            sys.exit("[vm] FAIL: e2fsck could not repair the root "
                     "filesystem:\n" + r.stdout[-2000:])
        subprocess.run(["dd", f"if={part}", f"of={CI_IMAGE}",
                        "bs=512", f"seek={lba}", "conv=notrunc",
                        "status=none"], check=True)
        os.unlink(part)

    old_print, old_state = state_of_marker()
    if not fresh and old_print == fingerprint and os.path.isfile(CI_IMAGE):
        if old_state != "clean":
            print("[vm] the CI copy was not shut down cleanly: "
                  "repairing its filesystem")
            fsck_copy()
            write_marker("clean")
        else:
            print(f"[vm] reusing the prepared CI copy: {CI_IMAGE}")
        return CI_IMAGE

    print(f"[vm] preparing the CI copy (once): {CI_IMAGE}")
    if os.path.exists(CI_IMAGE):
        os.unlink(CI_IMAGE)
    # A plain cp bypasses QEMU's image locking (an overlay would
    # take a lock the running VM refuses) and keeps the holes.
    subprocess.run(["cp", "--sparse=always", src, CI_IMAGE], check=True)

    # Extract the root partition, fsck it (a previously killed VM
    # leaves it dirty - the guest would drop to a maintenance
    # shell), patch grub.cfg, and put it back in place.
    part = CI_IMAGE + ".part"
    subprocess.run(["dd", f"if={CI_IMAGE}", f"of={part}",
                    "bs=512", f"skip={lba}", f"count={sectors}",
                    "status=none"], check=True)
    print("[vm] checking and patching the root filesystem")
    r = subprocess.run([e2fsck, "-fy", part],
                       capture_output=True, text=True)
    if r.returncode >= 4:        # 1-3 = fixed, >=4 = unfixable
        os.unlink(part)
        sys.exit("[vm] FAIL: e2fsck could not repair the root "
                 "filesystem:\n" + r.stdout[-2000:])

    cfg_path = part + ".grub.cfg"
    subprocess.run([debugfs, "-R", "dump /boot/grub/grub.cfg " + cfg_path,
                    part], check=True, capture_output=True)
    with open(cfg_path) as f:
        cfg = f.read()
    patched_cfg, count = patch_grub_cfg(cfg)
    if count == 0:
        os.unlink(part)
        sys.exit("[vm] FAIL: no GNU Mach multiboot line found in the "
                 "image grub.cfg - is this a Debian GNU/Hurd image?")
    print(f"[vm] serial console enabled on {count} boot entr"
          f"{'y' if count == 1 else 'ies'} ({CONSOLE_ARG})")
    with open(cfg_path, "w") as f:
        f.write(patched_cfg)

    # debugfs "write" creates the file in its *current* directory,
    # so cd to /boot/grub inside the same command file.
    cmds = part + ".debugfs.cmds"
    with open(cmds, "w") as f:
        f.write("cd /boot/grub\n"
                "rm grub.cfg\n"
                f"write {cfg_path} grub.cfg\n")
    subprocess.run([debugfs, "-w", "-f", cmds, part],
                   check=True, capture_output=True)

    # debugfs always exits 0, even when a command failed: verify
    # that the patched configuration really is in the filesystem.
    r = subprocess.run([debugfs, "-R", "cat /boot/grub/grub.cfg", part],
                       capture_output=True, text=True)
    if CONSOLE_ARG not in r.stdout:
        os.unlink(part)
        sys.exit("[vm] FAIL: the grub.cfg patch did not land in the "
                 "image\n" + r.stdout[-2000:])

    # A stale /run/network/ifstate shipped in the image makes the boot's
    # ifup skip eth0 ("already configured") while netdde never runs, so
    # the guest gets no 10.0.2.15 and the SSH hostfwd answers "Connection
    # reset".  Drop the file from the CI copy so every boot re-runs
    # ifup/DHCP.  debugfs rm on a missing file only prints an error.
    subprocess.run([debugfs, "-w", "-R", "rm /run/network/ifstate", part],
                   capture_output=True)

    # The driver logs in as root: that is its CI contract.  By
    # default the older preinstalled images shipped an empty root
    # password, the newer ones do not - so the CI COPY (never the
    # source) gets root's password hash CLEARED in /etc/shadow,
    # exactly like the grub.cfg patch above.  With --set-root-pass
    # the SHA-512 hash of that password is written instead, and
    # sshd is configured for root password logins (the 2222 host
    # forward), so "ssh -p 2222 root@127.0.0.1" works while the VM
    # runs.  Idempotent, verified after the write; a copy without
    # /etc/shadow (none known) keeps whatever login policy it has.
    shadow_path = part + ".shadow"
    try:
        subprocess.run([debugfs, "-R", "dump /etc/shadow " + shadow_path,
                        part], check=True, capture_output=True)
        # the dump holds password hashes: user-only, and removed on
        # EVERY exit path (success, sys.exit, exception)
        os.chmod(shadow_path, 0o600)
        with open(shadow_path) as f:
            shadow = f.read()
        if root_pass is None:
            field, action = "", "cleared"
        else:
            field, action = sha512_crypt(root_pass), "set"
        new_shadow, n = re.subn(r"(?m)^root:[^:]*:",
                                lambda m: "root:" + field + ":",
                                shadow, count=1)
        if n == 1 and new_shadow != shadow:
            replace_fs_file(debugfs, part, "/etc/shadow", new_shadow,
                            "root:" + field + ":")
            print(f"[vm] root password {action} on the CI copy")
            if root_pass is None:
                print("[vm] WARNING: the CI copy has NO root password: while a VM "
                      "runs, its serial unix socket is an "
                      "unauthenticated root shell.  Localhost only, never expose "
                      "it; use --set-root-pass (env-sourced) to set one.")
        else:
            print(f"[vm] root password already {action} on the CI copy")
    finally:
        try:
            os.unlink(shadow_path)
        except OSError:
            pass

    if root_pass is not None:
        # Root password logins over SSH: in sshd_config the FIRST
        # occurrence of a keyword wins, so prepend the directives -
        # that also overrides any sshd_config.d include.
        sshd_path = part + ".sshd_config"
        subprocess.run([debugfs, "-R",
                        "dump /etc/ssh/sshd_config " + sshd_path,
                        part], check=True, capture_output=True)
        if os.path.isfile(sshd_path) and os.path.getsize(sshd_path) > 0:
            with open(sshd_path) as f:
                sshd = f.read()
            header = "PermitRootLogin yes\nPasswordAuthentication yes\n"
            if not sshd.startswith(header):
                replace_fs_file(debugfs, part, "/etc/ssh/sshd_config",
                                header + sshd, "PermitRootLogin yes")
                print("[vm] sshd: root password logins enabled "
                      "on the CI copy")
            os.unlink(sshd_path)
        else:
            print("[vm] note: no /etc/ssh/sshd_config in the image; "
                  "root SSH password logins may stay disabled")

    if ssh_key is not None:
        # Root SSH key login: install the public key as
        # /root/.ssh/authorized_keys (dir 0700, file 0600) with debugfs,
        # like the shadow/sshd patches above.  PubkeyAuthentication is
        # on by default; the header above allows root logins.
        with open(ssh_key) as f:
            pub = f.read().strip()
        if not pub or " " not in pub:
            sys.exit(f"[vm] FAIL: {ssh_key} does not look like a public key")
        key_host = part + ".authorized_keys"
        cmds_key = part + ".ssh.cmds"
        with open(key_host, "w") as f:
            f.write(pub + "\n")
        with open(cmds_key, "w") as f:
            f.write("cd /root\n"
                    "mkdir .ssh\n"
                    "cd .ssh\n"
                    "rm authorized_keys\n"
                    f"write {key_host} authorized_keys\n"
                    "sif authorized_keys mode 0100600\n"
                    "sif /root/.ssh mode 040700\n")
        subprocess.run([debugfs, "-w", "-f", cmds_key, part],
                       check=True, capture_output=True)
        r = subprocess.run([debugfs, "-R", "cat /root/.ssh/authorized_keys",
                            part], capture_output=True, text=True)
        os.unlink(key_host)
        os.unlink(cmds_key)
        if pub not in r.stdout:
            sys.exit("[vm] FAIL: the authorized_keys patch did not land "
                     "in the image:\n" + r.stdout[-500:])
        print(f"[vm] ssh key {os.path.basename(ssh_key)} authorized "
              "for root on the CI copy")

    subprocess.run(["dd", f"if={part}", f"of={CI_IMAGE}",
                    "bs=512", f"seek={lba}", "conv=notrunc",
                    "status=none"], check=True)
    for tmp in (part, cfg_path, cmds):
        try:
            os.unlink(tmp)
        except OSError:
            pass          # already removed above (e.g. cmds after the shadow patch)

    with open(marker, "w") as f:
        f.write(fingerprint + " clean\n")
    return CI_IMAGE


# ------------------------------------------------------------------
# A virtual machine is already running with the image?


def find_running_vms(image):
    """Return the PIDs of the QEMU processes holding IMAGE open.

    Implemented by scanning /proc/*/fd (no external tools, works for
    the processes of the current user).
    """
    image = os.path.abspath(image)
    pids = []
    try:
        proc = os.listdir("/proc")
    except OSError:
        return pids
    for pid in proc:
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/comm") as f:
                comm = f.read().strip()
            if "qemu" not in comm:
                continue
            for fd in os.listdir(f"/proc/{pid}/fd"):
                try:
                    target = os.readlink(f"/proc/{pid}/fd/{fd}")
                except OSError:
                    continue
                if target == image:
                    pids.append(int(pid))
                    break
        except OSError:
            continue
    return sorted(pids)


# ------------------------------------------------------------------


def slirp_addrs(net):
    """slirp conventions for -net user,net=CIDR: guest <base>.15,
    gateway <base>.2, DNS <base>.3, netmask from the CIDR."""
    n = ipaddress.ip_network(net, strict=False)
    base = int(n.network_address)
    return (str(ipaddress.ip_address(base + 15)), str(n.netmask),
            str(ipaddress.ip_address(base + 2)),
            str(ipaddress.ip_address(base + 3)))


class SerialVM:
    """QEMU with the serial line on a local UNIX socket (raw bytes,
    not Telnet: the telnet chardev's IAC negotiation proved flaky).

    A UNIX socket, not a TCP port: a port picked with bind(0)/close()
    has a TOCTOU window in which any local process can grab it and
    receive the root login name and password.  The socket path is
    unique per run and lives in a sticky directory, so only this
    driver can connect to it.

    QEMU's stderr is captured in qemu.log and echoed whenever the
    process dies - never swallow the reason again.
    """

    def __init__(self, disk: str, memory: str = "1G"):
        # Unique per-run serial socket path (no TCP port to race for).
        self.sock_path = os.path.join(
            tempfile.gettempdir(),
            f"hurd-vm-serial-{os.getpid()}-{secrets.token_hex(4)}.sock")
        self.disk = disk
        self.memory = memory
        self.proc = None
        self.log = b""
        self.sock = None

    def _base_cmd(self, accel):
        # Boot the disk itself: the image's own GRUB, with the
        # patched grub.cfg, handles everything from there.
        # The host port forwarded to the guest SSH is configurable:
        # two concurrent VMs cannot share it (HURD_VM_SSH_PORT), and it
        # binds to loopback unless HURD_VM_SSH_BIND says otherwise.
        # HURD_VM_NET overrides the slirp subnet (e.g. 192.168.1.0/24).
        # HURD_VM_TAP=<ifname> switches to bridged networking: the guest
        # gets a REAL LAN address (pinned by the exported HURD_VM_GUEST_*
        # and the static fallback in the guest scripts) and is reachable
        # directly at that IP -- no hostfwd in this mode.  The tap
        # interface must exist beforehand, e.g.:
        #   sudo ip tuntap add dev hurdvm0 mode tap user $USER
        #   sudo ip link set hurdvm0 up
        # and be added to the LAN bridge (see README).
        tap = os.environ.get("HURD_VM_TAP", "")
        if tap:
            return [
                "qemu-system-x86_64", *accel, "-m", self.memory,
                "-smp", "2", "-no-reboot",
                "-drive", f"file={self.disk},cache=writeback,format=raw",
                "-netdev", f"tap,id=net0,ifname={tap},script=no,downscript=no",
                "-device", "e1000,netdev=net0",
                "-display", "none",
                "-serial", f"unix:{self.sock_path},server,nowait",
            ]
        ssh_port = os.environ.get("HURD_VM_SSH_PORT", "2222")
        ssh_bind = os.environ.get("HURD_VM_SSH_BIND", "127.0.0.1")
        net = os.environ.get("HURD_VM_NET", "")
        netarg = ""
        if net:
            # pin the guest address explicitly (slirp dhcpstart = base+15)
            addr = slirp_addrs(net)[0]
            netarg = f",net={net},dhcpstart={addr}"
        # Always forward on loopback; with HURD_VM_SSH_BIND set to
        # another host address, add a second forward on that address
        # (QEMU allows several hostfwd on different bind addresses).
        hostfwd = f"hostfwd=tcp:127.0.0.1:{ssh_port}-:22"
        if ssh_bind not in ("", "127.0.0.1", "localhost"):
            hostfwd += f",hostfwd=tcp:{ssh_bind}:{ssh_port}-:22"
        return [
            "qemu-system-x86_64", *accel, "-m", self.memory,
            # Two vCPUs: the guests compile (the Hurd, Mach) and a
            # single core makes every build painfully slow.
            "-smp", "2", "-no-reboot",
            # format=raw: silence QEMU's probing warning and lift the
            # block-0 write restriction it imposes on raw images
            "-drive", f"file={self.disk},cache=writeback,format=raw",
            *(["-drive", f"file={os.environ['HURD_VM_DATA']},cache=writeback,format=raw,if=ide,index=2"] if os.environ.get("HURD_VM_DATA") else []),
            "-net", f"user,{hostfwd}{netarg}",
            "-net", "nic,model=e1000",
            "-display", "none",
            "-serial", f"unix:{self.sock_path},server,nowait",
        ]

    def start(self, accel=None):
        # Bounded fallback: /dev/kvm may exist but be unusable (e.g. CI
        # runners: "failed to initialize kvm: Permission denied"), so
        # retry exactly once with TCG, never recursively.
        if accel is None:
            # accel is a LIST of argv items: "-accel tcg" must stay two
            # separate arguments, otherwise QEMU says "invalid option".
            accel = ["-enable-kvm"] if os.path.exists("/dev/kvm") else ["-accel", "tcg"]
        with open(QEMU_LOG, "wb") as errf:
            # the log may quote guest output: keep it user-only
            os.chmod(QEMU_LOG, 0o600)
            # start_new_session + stdin=DEVNULL: with --keep the driver
            # exits and leaves QEMU running; a new session makes that
            # QEMU immune to the SIGHUP sent to the terminal's process
            # group when the invoking shell or session ends, so the
            # SSH hostfwd stays up instead of dying with "connection
            # refused".
            # The serial socket is the root console: create it
            # user-only (umask 077 during QEMU start, then chmod 0600
            # once the file exists) so no other local user can connect
            # to the root login on /tmp's sticky-but-connectable dir.
            old_umask = os.umask(0o077)
            try:
                self.proc = subprocess.Popen(self._base_cmd(accel),
                                                 stdin=subprocess.DEVNULL,
                                                 stdout=subprocess.DEVNULL,
                                                 stderr=errf,
                                                 start_new_session=True)
            finally:
                os.umask(old_umask)
            deadline = time.time() + 30
            while time.time() < deadline:
                try:
                    # AF_UNIX: no port number to race for (TOCTOU).
                    self.sock = socket.socket(socket.AF_UNIX,
                                              socket.SOCK_STREAM)
                    self.sock.settimeout(5)
                    self.sock.connect(self.sock_path)
                    try:
                        os.chmod(self.sock_path, 0o600)
                    except OSError:
                        pass
                    return
                except OSError:
                    if self.proc.poll() is not None:
                        reason = self._qemu_tail()
                        if (accel == ["-enable-kvm"]
                                and ("kvm" in reason.lower()
                                     or "could not access" in reason.lower())):
                            print(f"[vm] KVM failed, falling back to "
                                  f"TCG:\n{reason}")
                            accel = ["-accel", "tcg"]
                            errf.close()
                            return self.start(["-accel", "tcg"])
                        if "Failed to get" in reason and "lock" in reason:
                            pids = find_running_vms(self.disk)
                            raise RuntimeError(
                                "virtual machine already running: "
                                + (", ".join(f"pid {p}" for p in pids)
                                   if pids else "unknown pid")
                                + " is using " + self.disk
                                + "; close it first")
                        if "/dev/net/tun" in reason:
                            print("[vm] hint: HURD_VM_TAP interface not usable by this "
                                  "user.  Either run the driver with sudo, or create a "
                                  "user-owned tap and bridge it:\n"
                                  "  sudo ip tuntap add dev <name> mode tap user $USER\n"
                                  "  sudo ip link set <name> up")
                        raise RuntimeError("QEMU exited early:\n" + reason)
                    time.sleep(0.5)
            raise RuntimeError("serial port never came up:\n" + self._qemu_tail())

    def _qemu_tail(self) -> str:
        try:
            with open(QEMU_LOG, "rb") as f:
                return f.read().decode("latin-1", "replace")[-2000:]
        except OSError:
            return "(no QEMU stderr captured)"

    def read_some(self, wait: float = 5.0) -> bytes:
        self.sock.settimeout(wait)
        try:
            data = self.sock.recv(65536)
        except socket.timeout:
            return b""
        self.log += data
        return data

    def wait_for(self, pattern: str, timeout: int) -> bool:
        rx = re.compile(pattern.encode())
        deadline = time.time() + timeout
        while time.time() < deadline:
            if rx.search(self.log):
                return True
            self.read_some(5)
            if self.proc.poll() is not None:
                raise RuntimeError("QEMU exited during wait for " + pattern)
        return False

    def send(self, line: str):
        self.sock.sendall(line.encode() + b"\r")

    def stop(self):
        if self.sock:
            self.sock.close()
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        try:
            os.unlink(self.sock_path)
        except OSError:
            pass


# ------------------------------------------------------------------


def read_root_pass():
    """The root password comes from the environment, never from argv
    (argv is world-readable in /proc/<pid>/cmdline).  Sources, in
    order: HURD_VM_ROOT_PASS, then the file named by
    HURD_VM_ROOT_PASS_FILE (which must not be group/world-readable).
    Returns None when neither is set."""
    val = os.environ.get("HURD_VM_ROOT_PASS", "")
    if val:
        return val
    path = os.environ.get("HURD_VM_ROOT_PASS_FILE", "")
    if path:
        try:
            mode = os.stat(path).st_mode & 0o777
        except OSError as e:
            sys.exit(f"[vm] FAIL: cannot stat HURD_VM_ROOT_PASS_FILE={path}: {e}")
        if mode & 0o077:
            sys.exit(f"[vm] FAIL: HURD_VM_ROOT_PASS_FILE={path} is "
                     f"mode {oct(mode)}; secrets must be 0600 (chmod 600)")
        with open(path) as f:
            val = f.read().strip()
        if val:
            return val
        sys.exit(f"[vm] FAIL: HURD_VM_ROOT_PASS_FILE={path} is empty")
    return None


def parse_args(argv):
    """argparse front-end; returns (rest, opts) like the historical
    hand-rolled parser: rest = [image, script?], opts = the option dict.
    Password flags are markers only — the password itself is read from
    the environment (never argv)."""
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("image", help="preinstalled disk image to boot")
    ap.add_argument("script", nargs="?", default=None,
                    help="guest script to run after login")
    ap.add_argument("--ram", default="1G", help="guest memory (default 1G)")
    ap.add_argument("--fresh", action="store_true",
                    help="rebuild the CI copy even if cached")
    ap.add_argument("--keep", action="store_true",
                    help="keep the VM alive after the script")
    ap.add_argument("--ssh-key", metavar="FILE", default=None,
                    help="authorize FILE (*.pub) for root SSH logins")
    ap.add_argument("--root-pass", action="store_true",
                    help="use the image's root password (read from "
                         "HURD_VM_ROOT_PASS / HURD_VM_ROOT_PASS_FILE)")
    ap.add_argument("--set-root-pass", action="store_true",
                    help="set root's password on the CI copy from the same "
                         "env source, then log in with it")
    ap.add_argument("--no-root-pass", action="store_true",
                    help="EXPLICIT opt-in to a passwordless root account "
                         "(INSECURE)")
    a = ap.parse_args(argv)
    opts = {"ram": a.ram, "fresh": a.fresh, "keep": a.keep,
            "root_pass": "FROM_ENV" if a.root_pass else None,
            "set_root_pass": "FROM_ENV" if a.set_root_pass else None,
            "ssh_key": a.ssh_key, "no_root_pass": a.no_root_pass}
    rest = [a.image] + ([a.script] if a.script is not None else [])
    return rest, opts


def run(src, script, opts):

    # The CI image path is interpolated into debugfs command files and
    # dd args: validate its charset before anything touches the disk.
    validate_ci_image_path()

    # Resolve the password flags against the environment (never argv).
    for flag in ("root_pass", "set_root_pass"):
        if opts[flag] == "FROM_ENV":
            opts[flag] = read_root_pass()
            if opts[flag] is None:
                print("[vm] FAIL: --" + flag.replace("_", "-")
                      + " given but neither HURD_VM_ROOT_PASS nor "
                      "HURD_VM_ROOT_PASS_FILE (0600) is set; passwords "
                      "are never accepted on the command line")
                return 2
    if not os.path.isfile(src):
        print(f"[vm] FAIL: no such image: {src}")
        return 2
    if opts["set_root_pass"] is not None and opts["root_pass"] is None:
        # The driver logs in over the serial line with the password it
        # just set on the CI copy.
        opts["root_pass"] = opts["set_root_pass"]
    ephemeral = False
    if (opts["root_pass"] is None and opts["set_root_pass"] is None
            and not opts["no_root_pass"]):
        # DEFAULT: a fresh RANDOM root password for THIS run — the
        # serial unix socket must never be an unauthenticated root
        # shell.  Passwordless is possible only via --no-root-pass.
        opts["set_root_pass"] = secrets.token_urlsafe(24)
        opts["root_pass"] = opts["set_root_pass"]
        ephemeral = True
    # Every in-place mutation of the CI copy (build, fsck, shadow
    # patch, marker) happens under the one shared lockfile.
    with ci_image_lock():
        disk = prepare_ci_image(src, opts["fresh"],
                                root_pass=opts["set_root_pass"],
                                ssh_key=opts["ssh_key"],
                                tag_override="pass-ephemeral" if ephemeral else None)
    if ephemeral:
        # the cache tag does not include the per-run password: patch
        # /etc/shadow of the (possibly reused) copy with this run's one
        with ci_image_lock():
            refresh_root_password(disk, opts["set_root_pass"])
        print("[vm] a fresh random root password was set on the CI copy "
              "for this run (never printed, never on argv)")
    marker = disk + ".ready"

    # From now on the copy is "dirty" until the guest has powered
    # off cleanly: a crash or a kill must not leave the marker
    # lying about a clean filesystem.
    with ci_image_lock():
        with open(marker) as f:
            fingerprint = f.read().split()[0]
        with open(marker, "w") as f:
            f.write(fingerprint + " dirty\n")

    vm = SerialVM(disk, memory=opts["ram"])
    vm.start()
    rc = 1
    try:
        print(f"[vm] waiting for the login prompt "
              f"(up to {TIMEOUT_LOGIN}s)...")
        if not vm.wait_for(r"login:", TIMEOUT_LOGIN):
            print("[vm] FAIL: no login prompt on the serial console")
            return 1
        print("[vm] login prompt reached, logging in as root")
        login_mark = len(vm.log)
        vm.send("root")
        # The stock image has no root password; custom images may.
        if not vm.wait_for(r"Password:|root@|# ", 120):
            print("[vm] FAIL: no response after the login name")
            return 1
        # Only scan the log SINCE the login name was sent: a boot
        # message containing "Password:" earlier must not make us send
        # the root password (or capture it in the serial log).
        if re.search(rb"Password:", vm.log[login_mark:]) and opts["root_pass"]:
            vm.send(opts["root_pass"])
        elif re.search(rb"Password:", vm.log[login_mark:]):
            print("[vm] FAIL: the image wants a root password; "
                  "pass --root-pass (password read from HURD_VM_ROOT_PASS "
                  "or HURD_VM_ROOT_PASS_FILE, never from argv)")
            return 1
        if not vm.wait_for(r"root@|# ", 120):
            print("[vm] FAIL: no shell prompt after login")
            return 1

        # With a custom slirp subnet (HURD_VM_NET=192.168.1.0/24), export
        # the matching guest address/gateway/DNS so the guest scripts
        # (guest_net in guest-inference.sh, guest-netfix.sh) use them
        # instead of the 10.0.2.x defaults.
        net = os.environ.get("HURD_VM_NET")
        if net:
            addr, mask, gw, dns = slirp_addrs(net)
            # in bridged mode (HURD_VM_TAP) the gateway/DNS are the real
            # LAN ones, not the slirp .2/.3: allow host-side override.
            # The values are sent UNQUOTED into a guest shell command
            # below, so they must be validated as plain IP addresses --
            # anything else would be guest command injection.
            gw = os.environ.get("HURD_VM_GW", gw)
            dns = os.environ.get("HURD_VM_DNS", dns)
            for var, val in (("HURD_VM_GW", gw), ("HURD_VM_DNS", dns)):
                try:
                    ipaddress.ip_address(val)
                except ValueError:
                    sys.exit(f"[vm] FAIL: {var}={val!r} is not an IP "
                             "address (it is sent to the guest shell)")
            mode = "tap" if os.environ.get("HURD_VM_TAP") else "slirp"
            vm.send("export HURD_VM_GUEST_ADDR=%s HURD_VM_GUEST_MASK=%s "
                    "HURD_VM_GUEST_GW=%s HURD_VM_GUEST_DNS=%s HURD_VM_MODE=%s"
                    % (addr, mask, gw, dns, mode))
            time.sleep(1)
            vm.read_some(1)

        if script is None:
            print("[vm] interactive boot complete")
            rc = 0
        else:
            with open(script) as f:
                body = f.read()
            vm.log = b""
            # Feed the script through a heredoc, then run it.
            #
            # The serial line has no flow control: lines sent
            # back-to-back overflow the guest tty buffer and the
            # heredoc silently loses bytes (the shell then never
            # sees its GUESTEOF terminator).  Each line is
            # therefore paced by its own echo: we wait until the
            # guest has echoed it back before sending the next.
            def send_paced(line):
                before = len(vm.log)
                vm.send(line)
                needle = line.strip().encode("utf-8", "replace")[-40:]
                deadline = time.time() + 15
                while (needle and time.time() < deadline
                       and needle not in vm.log[before:]):
                    vm.read_some(1)
                time.sleep(0.05)

            # Random heredoc delimiter: a script containing a line equal
            # to the fixed delimiter would terminate the heredoc early
            # and inject the rest of the file as shell commands.
            eof = "GUESTEOF_" + secrets.token_hex(8)
            send_paced(f"cat > /tmp/guest.sh <<'{eof}'")
            for line in body.splitlines():
                send_paced(line)
            send_paced(eof)
            vm.send("sh /tmp/guest.sh; echo GUESTRC=$?")
            if not vm.wait_for(r"GUESTRC=(\d+)", TIMEOUT_SCRIPT):
                print("[vm] FAIL: the guest script did not complete")
            else:
                m = re.search(rb"GUESTRC=(\d+)", vm.log)
                rc = 0 if int(m.group(1)) == 0 else 1
            print(vm.log.decode("latin-1", "replace")[-4000:])
        if opts["keep"]:
            # The serial unix socket closes when this driver exits, so the
            # SSH hostfwd is the only way back into a kept VM: bring the
            # guest sshd up and verify it answers locally before leaving
            # (sshd down -> "Connection closed" on the host port; eth0
            # unconfigured -> "Connection reset" at kex time).
            vm.send(
                "mkdir -p /run/sshd; ssh-keygen -A >/dev/null 2>&1; "
                "pgrep -x sshd >/dev/null 2>&1 "
                "|| { service ssh start >/dev/null 2>&1 || /usr/sbin/sshd; sleep 1; }; "
                "pgrep -l sshd; "
                "ifconfig -a 2>/dev/null | grep -E '^[a-z]|inet ' | head -8; "
                "ls -l /dev/eth* 2>&1 | head -3; "
                "showtrans /servers/socket/2 2>&1 | head -2; "
                "(netstat -ltn 2>/dev/null || cat /proc/net/tcp /proc/net/tcp6 "
                "2>/dev/null) | head -8; "
                # the hostfwd targets guest IPv4 :22; if sshd only listens
                # on IPv6 (or not at all), restart it bound to 0.0.0.0
                "if ! netstat -ltn 2>/dev/null | grep -q ':22 '; then "
                "echo 'WARN: no IPv4 :22 listener; restart sshd with "
                "ListenAddress=0.0.0.0'; "
                "pkill -x sshd 2>/dev/null || true; sleep 1; "
                "/usr/sbin/sshd -o ListenAddress=0.0.0.0 2>&1 || true; sleep 1; "
                "fi; "
                "netstat -ltn 2>/dev/null | grep ':22 ' || true; "
                "bash -c 'exec 3<>/dev/tcp/127.0.0.1/22 && head -c 30 <&3'; echo; "
                "bash -c 'exec 3<>/dev/tcp/${HURD_VM_GUEST_ADDR:-10.0.2.15}/22 "
                "&& head -c 30 <&3'; echo; "
                "echo SSHD-RC=$?")
            try:
                if vm.wait_for(r"SSHD-RC=\d+", 90):
                    print("[vm] guest sshd check (serial tail):")
                    print(vm.log.decode("latin-1", "replace")[-500:])
                    key = opts.get("ssh_key")
                    hint = (" -i " + key) if key else ""
                    print("[vm] kept VM reachable: ssh" + hint + " -p "
                          + os.environ.get("HURD_VM_SSH_PORT", "2222")
                          + " root@127.0.0.1")
            except RuntimeError:
                print("[vm] warning: the guest sshd check did not answer")
        if not opts["keep"]:
            # Shut the guest down cleanly and WAIT for it, even when
            # the guest script failed: killing QEMU mid-shutdown
            # leaves the filesystem inconsistent and the next run
            # pays a full e2fsck repair.  A powered-off guest makes
            # QEMU exit by itself (ACPI), so watch the process
            # instead of guessing a delay.
            vm.send("poweroff")
            print("[vm] waiting for the guest to power off...")
            deadline = time.time() + 300
            while time.time() < deadline and vm.proc.poll() is None:
                vm.read_some(5)
            if vm.proc.poll() is None:
                print("[vm] warning: the guest did not power off in "
                      "time; the CI copy will be repaired next run")
            else:
                print("[vm] guest powered off cleanly")
                with ci_image_lock():
                    with open(marker, "w") as f:
                        f.write(fingerprint + " clean\n")
    finally:
        with open(SERIAL_LOG, "wb") as logf:
            logf.write(vm.log)
        # the serial console is a root shell transcript: user-only
        os.chmod(SERIAL_LOG, 0o600)
        # --keep leaves QEMU running when the driver exits (the guest
        # is NOT powered off: the marker stays "dirty" and the next
        # run repairs the filesystem); the serial unix socket closes
        # with the driver but the 2222 SSH forward stays up.
        if not opts["keep"]:
            vm.stop()
        print("[vm] serial console saved to serial.log")
    return rc


def main():
    # Report progress live even when the output is redirected
    # (background runs), instead of buffering until the end.
    sys.stdout.reconfigure(line_buffering=True)
    rest, opts = parse_args(sys.argv[1:])
    if not rest:
        print(__doc__)
        return 2
    src = rest[0]
    script = rest[1] if len(rest) > 1 else None
    try:
        return run(src, script, opts)
    except Exception as e:
        print(f"[vm] {e}")
        try:
            with open(SERIAL_LOG, "rb") as f:
                tail = f.read()[-3000:]
            print("---- serial console (tail) ----")
            print(tail.decode("latin-1", "replace"))
        except OSError:
            pass
        return 1


if __name__ == "__main__":
    sys.exit(main())
