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
#   2. If it fails 2x in a row, kill OUR QEMU (matched by the exact
#      image path in its cmdline — never a bare "qemu-system" pattern)
#      and restart the VM cleanly.
#   3. Always enforce ConnectTimeout in ~/.ssh/config.

LOG=/var/log/vm-watchdog.log
VM_DIR=/home/claire/GNU-AI/mistral-vm-debian-hurd
IMG=$VM_DIR/debian-hurd-ci.img
# One shared lockfile with hurd_vm.py (CI_IMAGE + ".lock"): the image
# is NEVER removed (or mutated) without holding it.
LOCK=$VM_DIR/debian-hurd-ci.img.lock

# Host key pinned per VM in a dedicated known_hosts file (accept-new on
# first connect, refused on change) - never StrictHostKeyChecking=no.
# The options are kept as POSITIONAL PARAMETERS (the POSIX "array") so
# that `ssh "$@"` passes each one as a single quoted argv entry — an
# unquoted string would split on spaces and allow option injection.
set -- \
    -o ConnectTimeout=5 \
    -o ServerAliveInterval=10 \
    -o ServerAliveCountMax=2 \
    -i /home/claire/.ssh/hurd_vm_ed25519 \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=${HURD_VM_KNOWN_HOSTS:-/home/claire/.ssh/hurd_vm_known_hosts}" \
    -p 2222 \
    root@127.0.0.1
FAILS=/var/run/vm-watchdog.fails

echo "$(date -Is) watchdog check..." >> "$LOG"
if timeout 15 ssh "$@" 'echo ok' 2>/dev/null | grep -q ok; then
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
    # Kill ONLY the QEMU whose full command line references OUR image
    # (full path match on argv, not a substring pattern that would hit
    # unrelated qemu processes of other users/images).
    for pid in $(pgrep -f qemu-system 2>/dev/null); do
        if tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qF -- "$IMG"; then
            echo "$(date -Is) killing qemu pid $pid (uses $IMG)" >> "$LOG"
            kill -9 "$pid" 2>/dev/null
        fi
    done
    sleep 3
    # Never remove the CI image unlocked: take the same shared lockfile
    # hurd_vm.py uses for its in-place mutations; if another driver
    # holds it, skip the removal (the next --fresh rebuild handles it).
    if (
        flock -n 9 || exit 1
        rm -f -- "$IMG"
    ) 9>"$LOCK"; then
        echo "$(date -Is) CI image $IMG removed under lock" >> "$LOG"
    else
        echo "$(date -Is) lock $LOCK busy: image NOT removed" >> "$LOG"
    fi
    cd "$VM_DIR"
    setsid nohup python3 hurd_vm.py debian-hurd-amd64-20260314.img --keep \
        --ssh-key /home/claire/.ssh/hurd_vm_ed25519.pub >> "$LOG" 2>&1 < /dev/null &
    echo 0 > "$FAILS"
    echo "$(date -Is) VM restarted (pid $!)" >> "$LOG"
fi
