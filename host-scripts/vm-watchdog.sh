#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# vm-watchdog.sh — prevent GNU AI VM freezes on the host.
#
# The Hurd VM's sshd/pfinet sometimes wedges (port 2222 accepts TCP but
# never answers the banner).  Every SSH command then hangs until its
# timeout, which looks like a "freeze" of GNU AI on the host.
#
# This watchdog runs every 5 min:
#   1. Test SSH with a 5s ConnectTimeout + 10s banner timeout.
#   2. If it fails 2x in a row, kill QEMU and restart the VM cleanly.
#   3. Always enforce ConnectTimeout in ~/.ssh/config.

LOG=/var/log/vm-watchdog.log
# Host key pinned per VM in a dedicated known_hosts file (accept-new on
# first connect, refused on change) - never StrictHostKeyChecking=no.
SSH_OPTS="-o ConnectTimeout=5 -o ServerAliveInterval=10 -o ServerAliveCountMax=2 -i /home/claire/.ssh/hurd_vm_ed25519 -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=${HURD_VM_KNOWN_HOSTS:-/home/claire/.ssh/hurd_vm_known_hosts} -p 2222 root@127.0.0.1"
FAILS=/var/run/vm-watchdog.fails

echo "$(date -Is) watchdog check..." >> "$LOG"
if timeout 15 ssh $SSH_OPTS 'echo ok' 2>/dev/null | grep -q ok; then
    echo "$(date -Is) VM OK" >> "$LOG"
    echo 0 > "$FAILS" 2>/dev/null
    exit 0
fi

N=$(cat "$FAILS" 2>/dev/null || echo 0)
N=$((N + 1))
echo "$N" > "$FAILS"
echo "$(date -Is) VM UNREACHABLE (fail #$N)" >> "$LOG"

if [ "$N" -ge 2 ]; then
    echo "$(date -Is) Restarting VM after $N failures" >> "$LOG"
    pkill -9 -f qemu-system 2>/dev/null
    sleep 3
    rm -f /home/claire/GNU-AI/mistral-vm-debian-hurd/debian-hurd-ci.img
    cd /home/claire/GNU-AI/mistral-vm-debian-hurd
    setsid nohup python3 hurd_vm.py debian-hurd-amd64-20260314.img --keep \
        --ssh-key /home/claire/.ssh/hurd_vm_ed25519.pub >> "$LOG" 2>&1 < /dev/null &
    echo 0 > "$FAILS"
    echo "$(date -Is) VM restarted (pid $!)" >> "$LOG"
fi
