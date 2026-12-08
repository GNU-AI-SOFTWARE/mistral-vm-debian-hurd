#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# test-watchdog.sh — phase 6.2 acceptance on the Hurd VM:
#   1. all nodes alive -> watchdog --once exits 0, no incident;
#   2. kill /orchestrate -> watchdog detects it (< 10 s), journals a
#      node-dead incident in /db and remounts it (recovery 4.2);
#   3. the orchestrator metrics expose gnuai_heartbeat_timestamp.
# Skips (77) outside the VM.

set -u

if [ "${GNUAI_VM_TEST:-0}" != "1" ] || [ ! -e /orchestrate ]; then
    echo "test-watchdog: SKIP: not in the Hurd VM (GNUAI_VM_TEST=1, /orchestrate mounted)"
    exit 77
fi

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
STATUS=$(mktemp /tmp/watchdog-status.XXXXXX.json)
trap 'rm -f "$STATUS"' EXIT
FAIL=0
say() { printf '%s\n' "$*"; }
fail() { say "test-watchdog: FAIL: $*"; FAIL=1; }

# --- 1. healthy pass ------------------------------------------------------
out=$(STATUS="$STATUS" sh "$HERE/guest-watchdog.sh" --once 2>&1); rc=$?
[ $rc = 0 ] || fail "healthy pass must exit 0: $out"
grep -q '"dead": 0' "$STATUS" || fail "status must report dead=0: $(cat "$STATUS")"

# --- 2. kill /orchestrate, watchdog must detect < 10 s and heal ------------
INC_BEFORE=$(printf '%s\n' '{"select": "incidents", "limit": 4096}' >> /db; sleep 1; cat /db | grep -c 'node-dead' || true)
settrans -fg /orchestrate 2>/dev/null
sleep 1
T0=$(date +%s)
out=$(STATUS="$STATUS" sh "$HERE/guest-watchdog.sh" --once 2>&1); rc=$?
T1=$(date +%s)
DETECT=$((T1 - T0))
[ "$DETECT" -lt 10 ] || fail "detection took ${DETECT}s (must be < 10s)"
[ $rc = 1 ] || fail "a dead node must make --once exit 1: $out"
# the watchdog remounted /orchestrate: it answers again
sleep 2
printf '%s\n' '{"command": "status"}' >> /orchestrate 2>/dev/null
sleep 1
grep -q '"state"' /orchestrate 2>/dev/null \
    || fail "orchestrate must be remounted and answering after the watchdog pass"
# incident journaled in /db
INC_AFTER=$(printf '%s\n' '{"select": "incidents", "limit": 4096}' >> /db; sleep 1; cat /db | grep -c 'node-dead' || true)
[ "$INC_AFTER" -gt "$INC_BEFORE" ] \
    || fail "a node-dead incident must be journaled in /db ($INC_BEFORE -> $INC_AFTER)"

# --- 3. heartbeat gauge in the metrics ------------------------------------
M=$(printf '%s\n' '{"command": "metrics"}' >> /orchestrate; sleep 1; cat /orchestrate)
printf '%s' "$M" | grep -q 'gnuai_heartbeat_timestamp' \
    || fail "metrics must expose gnuai_heartbeat_timestamp"

if [ "$FAIL" = 0 ]; then
    say "test-watchdog: OK (detected in ${DETECT}s, incident journaled, healed)"
    exit 0
fi
exit 1
