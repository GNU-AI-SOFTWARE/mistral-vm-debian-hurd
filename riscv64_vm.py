#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>

"""Headless Debian riscv64 driver (QEMU rv64, TCG): boot the preinstalled
GNOME image with the serial line on a local TCP socket, log in as
claire, and run a guest script over the serial console.

    riscv64_vm.py <script.sh> [--ram 4G] [--smp 4] [--port N]

The data disk (work copy) must already carry /gnuai-trees.tar.gz
(injected from the host with debugfs).  The guest script's output is
echoed live and captured to riscv64-serial.log (mode 0600).

The login password is NEVER hardcoded and NEVER taken from argv
(visible in `ps`): set the env var RISCV64_PASSWORD, or point
RISCV64_PASSWORD_FILE at a 0600 file containing it.
"""

import argparse
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
QH = "/home/claire/qemu-hurd"
KERNEL = os.path.join(QH, "vmlinuz")
INITRD = os.path.join(QH, "initrd.img")
DISK = os.environ.get("RISCV64_ROOT_IMG",
                      "/home/claire/tmp/riscv64-root.qcow2")
SEED = os.path.join(QH, "seed.img")
DATA = os.environ.get("RISCV64_DATA_IMG",
                      "/home/claire/tmp/riscv64-data.img")
LOG = os.path.join(HERE, "riscv64-serial.log")


def read_password():
    """Login password from the environment, never from argv.
    RISCV64_PASSWORD first, then the 0600 file named by
    RISCV64_PASSWORD_FILE.  Returns None when neither is set."""
    val = os.environ.get("RISCV64_PASSWORD", "")
    if val:
        return val
    path = os.environ.get("RISCV64_PASSWORD_FILE", "")
    if path:
        mode = os.stat(path).st_mode & 0o777
        if mode & 0o077:
            sys.exit(f"[vm] FAIL: RISCV64_PASSWORD_FILE={path} is mode "
                     f"{oct(mode)}; secrets must be 0600 (chmod 600)")
        with open(path) as f:
            val = f.read().strip()
        if val:
            return val
        sys.exit(f"[vm] FAIL: RISCV64_PASSWORD_FILE={path} is empty")
    return None


def free_port():
    """An ephemeral port picked by the OS (no fixed 4444 to collide with
    a lingering VM)."""
    probe = socket.socket()
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    return port


def main():
    ap = argparse.ArgumentParser(
        description="Headless Debian riscv64 QEMU driver (serial console)")
    ap.add_argument("script", nargs="?", default=None,
                    help="guest script to run after login")
    ap.add_argument("--ram", default="4G", help="guest memory (default 4G)")
    ap.add_argument("--smp", default="4", help="guest vCPUs (default 4)")
    ap.add_argument("--port", type=int, default=0,
                    help="host serial TCP port (default 0 = ephemeral)")
    args = ap.parse_args()   # a missing value is a clean usage error

    password = read_password()
    # Serial line on a UNIX socket, not a TCP port: a port picked with
    # bind(0)/close() has a TOCTOU window in which any local process
    # can grab it and receive the login name and password.  --port is
    # kept for compatibility but no longer used for the serial line.
    if args.port > 0:
        print("[vm] note: --port is ignored; the serial line uses a "
              "per-run unix socket (TCP port TOCTOU)")
    sock_path = os.path.join(
        tempfile.gettempdir(),
        f"riscv64-vm-serial-{os.getpid()}-{secrets.token_hex(4)}.sock")

    logf = open(LOG, "wb")
    os.chmod(LOG, 0o600)     # serial console transcript: user-only
    # serial socket = root console: create it user-only
    old_umask = os.umask(0o077)
    qemu = subprocess.Popen([
        "qemu-system-riscv64",
        "-machine", "virt", "-cpu", "rv64", "-smp", args.smp, "-m", args.ram,
        "-bios", "default",
        "-kernel", KERNEL, "-initrd", INITRD,
        "-append", "root=/dev/vda1 rw console=ttyS0",
        "-drive", f"file={DISK},if=virtio,format=qcow2",
        "-drive", f"file={DATA},if=virtio,format=raw",
        "-drive", f"file={SEED},if=virtio,format=raw,readonly=on",
        "-display", "none",
        "-serial", f"unix:{sock_path},server,nowait",
        "-netdev", "user,id=n0,hostfwd=tcp:127.0.0.1:2223-:22",
        "-device", "virtio-net-pci,netdev=n0",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    os.umask(old_umask)
    print(f"[vm] qemu pid={qemu.pid} serial unix {sock_path}")

    sock = None
    for _ in range(60):
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.settimeout(5)
            sock.connect(sock_path)
            try:
                os.chmod(sock_path, 0o600)
            except OSError:
                pass
            break
        except OSError:
            time.sleep(1)
    if sock is None:
        print("[vm] FAIL: serial port never came up")
        qemu.kill()
        return 1
    sock.settimeout(1.0)

    buf = b""

    def read_until(pattern, timeout):
        """Wait until the REGEX PATTERN appears in the buffer; consume
        and return everything up to the end of the match."""
        nonlocal buf
        rx = re.compile(pattern.encode())
        end = time.time() + timeout
        while time.time() < end:
            m = rx.search(buf)
            if m:
                out, buf = buf[:m.end()], buf[m.end():]
                logf.write(out); logf.flush()
                sys.stdout.write(out.decode("utf-8", "replace"))
                sys.stdout.flush()
                return out.decode("utf-8", "replace")
            try:
                chunk = sock.recv(65536)
                if chunk:
                    buf += chunk
            except socket.timeout:
                pass
        return None

    def send(line):
        sock.sendall(line.encode() + b"\n")

    def send_paced(line, timeout=15):
        """Send one line and wait until the guest tty has echoed it back
        before returning: the serial line has no flow control, and lines
        sent back-to-back overflow the guest tty buffer (the heredoc
        below would silently lose bytes)."""
        nonlocal buf
        before = len(buf)
        send(line)
        needle = line.strip().encode("utf-8", "replace")[-40:]
        deadline = time.time() + timeout
        while needle and time.time() < deadline and needle not in buf[before:]:
            try:
                chunk = sock.recv(65536)
                if chunk:
                    buf += chunk
                    logf.write(chunk); logf.flush()
            except socket.timeout:
                pass
        time.sleep(0.05)

    print("[vm] waiting for login prompt (up to 600s, riscv64 TCG is slow)...")
    if read_until("login:", 600) is None:
        print("[vm] FAIL: no login prompt")
        qemu.kill()
        return 1
    print("[vm] login prompt reached, logging in as claire")
    time.sleep(0.5)
    send("claire")
    if read_until("Password:", 60) is not None:
        if password is None:
            print("[vm] FAIL: the image asks for a password but neither "
                  "RISCV64_PASSWORD nor RISCV64_PASSWORD_FILE (0600) is set; "
                  "passwords are never hardcoded or taken from argv")
            qemu.kill()
            return 1
        time.sleep(0.5)
        send(password)
    # wait for the shell prompt (single wait for either prompt char)
    if read_until(r"[#$]", 120) is None:
        print("[vm] FAIL: no shell prompt after login")
        qemu.kill()
        return 1
    print("[vm] shell ready")
    time.sleep(1)
    buf = b""

    if args.script:
        with open(args.script, "rb") as f:
            payload = f.read()
        # Random heredoc delimiter: a script containing a line equal to
        # the fixed delimiter would otherwise terminate the heredoc early
        # and inject the rest of the file as shell commands.
        eof = "GUESTEOF_" + secrets.token_hex(8)
        send_paced(f"cat > /tmp/guest.sh <<'{eof}'")
        # send line by line, each paced by its own echo: the serial line
        # has no flow control and a 4000-byte burst overflows the tty
        for line in payload.decode("utf-8", "replace").splitlines():
            send_paced(line)
        send_paced(eof)
        send("sh /tmp/guest.sh; echo GUESTRC=$?")
        # NB: the tty echoes the heredoc and the command line, so match
        # only the line-anchored OUTPUT sentinel "\r\nGUESTRC=".
        out = read_until(r"\r\nGUESTRC=(\d+)", 3600)
        time.sleep(2)
        # Propagate the guest script's exit code as OUR exit code.
        if out is None:
            print("[vm] FAIL: no GUESTRC sentinel from the guest script")
            guest_rc = 1
        else:
            m = re.search(r"\r\nGUESTRC=(\d+)", out)
            guest_rc = int(m.group(1)) & 0xFF if m else 1
        print(f"[vm] guest script exit code: {guest_rc}")
    else:
        guest_rc = 0

    send("sudo poweroff")
    time.sleep(10)
    try:
        qemu.terminate()
    except OSError:
        pass
    time.sleep(2)
    try:
        qemu.kill()
    except OSError:
        pass
    try:
        os.unlink(sock_path)
    except OSError:
        pass
    logf.close()
    print("[vm] done, serial log:", LOG)
    return guest_rc


if __name__ == "__main__":
    sys.exit(main())
