#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>

"""Headless Debian riscv64 driver (QEMU rv64, TCG): boot the preinstalled
GNOME image with the serial line on a local TCP socket, log in as
claire/hurd, and run a guest script over the serial console.

    riscv64_vm.py <script.sh> [--ram 4G] [--smp 4]

The data disk (work copy) must already carry /gnuai-trees.tar.gz
(injected from the host with debugfs).  The guest script's output is
echoed live and captured to riscv64-serial.log.
"""

import os
import secrets
import socket
import subprocess
import sys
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
PORT = int(os.environ.get("RISCV64_SERIAL_PORT", "4444"))


def main():
    script = None
    ram, smp = "4G", "4"
    args = sys.argv[1:]
    i = 0
    while i < len(args):
        if args[i] == "--ram":
            ram = args[i + 1]; i += 2
        elif args[i] == "--smp":
            smp = args[i + 1]; i += 2
        else:
            script = args[i]; i += 1

    logf = open(LOG, "wb")
    qemu = subprocess.Popen([
        "qemu-system-riscv64",
        "-machine", "virt", "-cpu", "rv64", "-smp", smp, "-m", ram,
        "-bios", "default",
        "-kernel", KERNEL, "-initrd", INITRD,
        "-append", "root=/dev/vda1 rw console=ttyS0",
        "-drive", f"file={DISK},if=virtio,format=qcow2",
        "-drive", f"file={DATA},if=virtio,format=raw",
        "-drive", f"file={SEED},if=virtio,format=raw,readonly=on",
        "-display", "none",
        "-serial", f"tcp:127.0.0.1:{PORT},server,nowait",
        "-netdev", "user,id=n0,hostfwd=tcp:127.0.0.1:2223-:22",
        "-device", "virtio-net-pci,netdev=n0",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(f"[vm] qemu pid={qemu.pid} serial tcp 127.0.0.1:{PORT}")

    sock = None
    for _ in range(60):
        try:
            sock = socket.create_connection(("127.0.0.1", PORT), timeout=5)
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
        nonlocal buf
        end = time.time() + timeout
        while time.time() < end:
            if pattern.encode() in buf:
                idx = buf.index(pattern.encode()) + len(pattern)
                out, buf = buf[:idx], buf[idx:]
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

    print("[vm] waiting for login prompt (up to 600s, riscv64 TCG is slow)...")
    if read_until("login:", 600) is None:
        print("[vm] FAIL: no login prompt")
        qemu.kill()
        return 1
    print("[vm] login prompt reached, logging in as claire")
    time.sleep(0.5)
    send("claire")
    if read_until("Password:", 60) is not None:
        time.sleep(0.5)
        send("hurd")
    # wait for the shell prompt
    if read_until("$", 120) is None and read_until("#", 120) is None:
        print("[vm] FAIL: no shell prompt after login")
        qemu.kill()
        return 1
    print("[vm] shell ready")
    time.sleep(1)
    buf = b""

    if script:
        with open(script, "rb") as f:
            payload = f.read()
        # Random heredoc delimiter: a script containing a line equal to
        # the fixed delimiter would otherwise terminate the heredoc early
        # and inject the rest of the file as shell commands.
        eof = "GUESTEOF_" + secrets.token_hex(8)
        send(f"cat > /tmp/guest.sh <<'{eof}'")
        time.sleep(0.3)
        # send in chunks to stay well under any tty line limits
        for off in range(0, len(payload), 4000):
            sock.sendall(payload[off:off + 4000])
            time.sleep(0.05)
        send(eof)
        time.sleep(0.5)
        send("sh /tmp/guest.sh; echo GUESTRC=$?")
        # NB: the tty echoes the heredoc and the command line, so match
        # only line-anchored OUTPUT sentinels ("\r\nGUESTRC=" / "\r\n=== BENCH")
        read_until("\r\nGUESTRC=", 3600)
        time.sleep(2)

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
    logf.close()
    print("[vm] done, serial log:", LOG)
    return 0


if __name__ == "__main__":
    sys.exit(main())
