#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# test_security.sh — hostile-input tests for the host-side entry points
# of this repo.  Every case must produce a clean, readable error (or a
# clean refusal) and must NOT execute the injected payload: no marker
# file may appear, no crash (rc 139), no hang (rc 124 from timeout).
#
# Each invocation is wrapped in `timeout`.  Exit 0 iff all cases pass.
#
# Usage: tests/test_security.sh

set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
WORK=$(mktemp -d /tmp/sec-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

say()  { printf '%s\n' "$*"; }
ok()   { PASS=$((PASS + 1)); say "PASS: $1"; }
bad()  { FAIL=$((FAIL + 1)); say "FAIL: $1"; }

# expect_reject <desc> <expected-rc> <cmd...>
# Runs cmd under timeout; PASS iff rc == expected-rc (clean refusal),
# rc is not 124 (hang) / 139 (crash), and output is readable (non-empty).
expect_reject() {
    desc=$1; want=$2; shift 2
    out=$(timeout 15 "$@" 2>&1); rc=$?
    if [ "$rc" = "$want" ] && [ "$rc" != 124 ] && [ "$rc" != 139 ] && [ -n "$out" ]; then
        ok "$desc (rc=$rc: $(printf '%s' "$out" | head -1 | cut -c1-100))"
    else
        bad "$desc (rc=$rc want=$want; out: $(printf '%s' "$out" | head -2 | tr '\n' '|' | cut -c1-160))"
    fi
}

# expect_no_marker <desc> <marker-path>
expect_no_marker() {
    if [ ! -e "$2" ]; then ok "$1 (no side effect)"; else bad "$1 (MARKER $2 WAS CREATED)"; fi
}

PWN="$WORK/pwned"
mkdir -p "$WORK/payload"

# --- 1. hurd-vm-clip.sh: hostile HURD_VM_SSH_KEY ---------------------------
# Pre-fix, the unquoted $SSH string let `$(...)` in the key run on the
# host.  Post-fix the key is one quoted argv entry: ssh just fails.
expect_reject "hurd-vm-clip: injected ssh key" 255 env \
    HURD_VM_SSH_KEY="\$(touch $PWN)" "$ROOT/scripts/hurd-vm-clip.sh" show
expect_no_marker "hurd-vm-clip: no command execution" "$PWN"

# --- 2. sync-to-vm.sh: hostile port / key / dest ---------------------------
expect_reject "sync-to-vm: hostile HURD_VM_PORT" 1 env \
    HURD_VM_PORT="2222; touch $PWN" sh "$ROOT/scripts/sync-to-vm.sh"
expect_no_marker "sync-to-vm: no command execution via PORT" "$PWN"
expect_reject "sync-to-vm: hostile HURD_VM_KEY" 1 env \
    HURD_VM_KEY="\$(touch $PWN)" sh "$ROOT/scripts/sync-to-vm.sh"
expect_no_marker "sync-to-vm: no command execution via KEY" "$PWN"
expect_reject "sync-to-vm: hostile HURD_VM_GNUAI (remote injection)" 1 env \
    HURD_VM_GNUAI='/root/x"; touch '"$PWN" sh "$ROOT/scripts/sync-to-vm.sh"
expect_no_marker "sync-to-vm: no command execution via DST" "$PWN"

# --- 3. run-vm-check.sh: hostile env ---------------------------------------
expect_reject "run-vm-check: hostile HURD_VM_PORT" 1 env \
    HURD_VM_PORT="2222; touch $PWN" sh "$ROOT/scripts/run-vm-check.sh"
expect_no_marker "run-vm-check: no command execution via PORT" "$PWN"
expect_reject "run-vm-check: hostile N_LLM" 1 env \
    N_LLM='32; touch '"$PWN" sh "$ROOT/scripts/run-vm-check.sh" --no-build
expect_no_marker "run-vm-check: no command execution via N_LLM" "$PWN"

# --- 4. inject-src.sh: hostile file name (debugfs injection) ---------------
# NB: the injected `touch pwned` must be slash-free so the hostile NAME
# itself stays a creatable file name; the marker then lands in the cwd.
q='evil"; touch pwned; #.tar.gz'
printf 'x' > "$WORK/payload/$q"
expect_reject "inject-src: quote/semicolon file name" 1 \
    sh "$ROOT/scripts/inject-src.sh" "$WORK/payload/$q"
( cd "$WORK" && timeout 15 sh "$ROOT/scripts/inject-src.sh" "payload/$q" >/dev/null 2>&1 )
expect_no_marker "inject-src: no debugfs command execution" "$WORK/pwned"
printf 'x' > "$WORK/payload/evil name.tar.gz"
expect_reject "inject-src: space in file name" 1 \
    sh "$ROOT/scripts/inject-src.sh" "$WORK/payload/evil name.tar.gz"
# a SAFE name must pass the charset validation: with a fake (existing)
# image the script must get PAST validation and fail later, inside
# hurd_vm.root_partition, on the missing MBR signature.
printf 'x' > "$WORK/fake.img"
printf 'x' > "$WORK/payload/ok-name_1.0.tar.gz"
out=$(timeout 15 env HURD_VM_CI_IMAGE="$WORK/fake.img" \
    sh "$ROOT/scripts/inject-src.sh" "$WORK/payload/ok-name_1.0.tar.gz" 2>&1); rc=$?
if [ "$rc" != 124 ] && printf '%s' "$out" | grep -q 'MBR'; then
    ok "inject-src: safe file name passes validation (rc=$rc)"
else
    bad "inject-src: safe name rejected by validation? (rc=$rc out=$(printf '%s' "$out" | head -1 | cut -c1-100))"
fi

# --- 5. provision-node.sh: hostile node id (path traversal / JSON) --------
DBF="$WORK/db"
: > "$DBF"
expect_reject "provision: node id with ../ traversal" 1 env DB="$DBF" \
    sh "$ROOT/scripts/provision-node.sh" '../../../tmp/evil' 'http://127.0.0.1:1' "$WORK/nodes"
[ ! -e /tmp/evil ] && ok "provision: no traversal dir created" || bad "provision: /tmp/evil created"
expect_reject "provision: node id with JSON quote injection" 1 env DB="$DBF" \
    sh "$ROOT/scripts/provision-node.sh" 'x","status":"pwned","z":"' 'http://127.0.0.1:1' "$WORK/nodes"
expect_reject "provision: node id with shell metacharacters" 1 env DB="$DBF" \
    sh "$ROOT/scripts/provision-node.sh" 'node; touch '"$PWN" 'http://127.0.0.1:1' "$WORK/nodes"
expect_no_marker "provision: no command execution via NODE" "$PWN"
if grep -q pwned "$DBF" 2>/dev/null; then
    bad "provision: injected JSON reached /db"
else
    ok "provision: /db log free of injected JSON"
fi

# --- 6. node-config.sh: newline/quote payload (JSON line injection) --------
DBF2="$WORK/db2"
: > "$DBF2"
PAYLOAD=$(printf '{"a": 1}\n{\\"injected\\": true}\n"quote: \\" backslash: \\\\')
timeout 15 env DB="$DBF2" sh "$ROOT/scripts/node-config.sh" put "$PAYLOAD" >/dev/null 2>&1
rc=$?
# The hostile payload contained a newline + a fake JSON object: if the
# newline had survived, the /db log would have gained an extra line that
# parses as a top-level {"injected": true}.  Post-fix the payload is one
# escaped JSON string inside a single valid line.
res=$(tail -1 "$DBF2" | python3 -c '
import json, sys
r = json.loads(sys.stdin.read())          # last line must be valid JSON
p = r["row"]["payload"]
assert isinstance(p, str) and "injected" in p, "payload data lost"
print("valid")
' 2>/dev/null || echo invalid)
nlines=$(wc -l < "$DBF2")
if [ "$rc" != 124 ] && [ "$rc" != 139 ] && [ "$res" = valid ] && [ "$nlines" = 2 ]; then
    ok "node-config: hostile payload stored as one escaped JSON line"
else
    bad "node-config: payload broke the /db line protocol (rc=$rc res=$res lines=$nlines)"
fi

# --- summary ---------------------------------------------------------------
say "----"
say "test_security: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
exit 0
