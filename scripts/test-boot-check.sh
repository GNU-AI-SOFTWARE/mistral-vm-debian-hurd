#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# test-boot-check.sh — phase 6.1 acceptance on the Hurd VM: the post-boot
# self-check must report ok=true with the fleet up and boot < 60 s.
# Skips (77) outside the VM (needs mounted /db /llm /orchestrate).

set -u

if [ "${GNUAI_VM_TEST:-0}" != "1" ] || [ ! -e /orchestrate ]; then
    echo "test-boot-check: SKIP: not in the Hurd VM (GNUAI_VM_TEST=1, /orchestrate mounted)"
    exit 77
fi

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPORT=$(mktemp /tmp/boot-report-test.XXXXXX.json)
trap 'rm -f "$REPORT"' EXIT

# simulate a boot that started 5 s ago: boot_seconds must be < 60
BOOT_START=$(( $(date +%s) - 5 )) REPORT="$REPORT" N_LLM=0 \
    sh "$HERE/guest-boot-check.sh" > /tmp/boot-check-test.log 2>&1
rc=$?
tail -2 /tmp/boot-check-test.log

[ $rc = 0 ] || { echo "test-boot-check: FAIL: boot-check exited $rc"; cat "$REPORT"; exit 1; }

python3 - "$REPORT" <<'PYEOF' || exit 1
import json, sys
r = json.load(open(sys.argv[1]))
fail = []
if r["ok"] is not True: fail.append("ok is not true")
if r["db"] is not True: fail.append("db down")
if r["orchestrate"] is not True: fail.append("orchestrate down")
if r["api"] is not True: fail.append("api down")
if r["web"] is not True: fail.append("web down")
if not (r["llm_up"] >= 32): fail.append(f"llm_up={r['llm_up']} < 32")
if not (r["boot_seconds"] < 60): fail.append(f"boot_seconds={r['boot_seconds']} >= 60")
if fail:
    for f in fail: print("test-boot-check: FAIL:", f)
    sys.exit(1)
print("test-boot-check: OK", {k: r[k] for k in ("ok","boot_seconds","llm_up","db","orchestrate","api","web")})
PYEOF
rc=$?
[ $rc = 0 ] && echo "test-boot-check: OK"
exit $rc
