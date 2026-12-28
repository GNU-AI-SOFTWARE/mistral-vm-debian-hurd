#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# selfcheck.sh — static sanity gate for every hand-written script of
# this repo:
#   1. `sh -n` (POSIX syntax check) on every *.sh  — FATAL on failure;
#   2. `python3 -m py_compile` on every *.py       — FATAL on failure;
#   3. `shellcheck` on every *.sh when installed   — findings are
#      reported; only severity "error" fails the run (the repo still
#      carries historical style warnings, fixing them is out of scope).
#
# Usage: tests/selfcheck.sh [path-to-repo]     (default: parent of tests/)
# Exit 0 iff every syntax check passed (and no shellcheck *error*).

set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=${1:-$(CDPATH= cd -- "$HERE/.." && pwd)}
WORK=$(mktemp -d /tmp/selfcheck.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

fail=0

echo "== selfcheck: root=$ROOT"

find "$ROOT" -path "$ROOT/.git" -prune -o -type f -name '*.sh' -print | sort > "$WORK/sh.list"
find "$ROOT" -path "$ROOT/.git" -prune -o -type f -name '*.py' -print | sort > "$WORK/py.list"

# --- 1. sh -n on every shell script ---------------------------------------
shn_fail=0
shn_n=0
while IFS= read -r f; do
    shn_n=$((shn_n + 1))
    if ! sh -n "$f" 2>"$WORK/err"; then
        echo "SYNTAX-FAIL: $f"
        cat "$WORK/err"
        shn_fail=$((shn_fail + 1))
    fi
done < "$WORK/sh.list"
[ "$shn_fail" = 0 ] || fail=1
echo "sh -n: $shn_n script(s) checked, failures=$shn_fail"

# --- 2. py_compile on every Python file ------------------------------------
py_fail=0
py_n=0
while IFS= read -r f; do
    py_n=$((py_n + 1))
    if ! python3 -m py_compile "$f" 2>"$WORK/err"; then
        echo "PYCOMPILE-FAIL: $f"
        cat "$WORK/err"
        py_fail=$((py_fail + 1))
    fi
done < "$WORK/py.list"
[ "$py_fail" = 0 ] || fail=1
echo "py_compile: $py_n file(s) checked, failures=$py_fail"

# --- 3. shellcheck (optional) ----------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
    sc_err=0
    sc_all=0
    while IFS= read -r f; do
        n=$(shellcheck --severity=warning "$f" 2>&1 | grep -c 'SC[0-9]')
        sc_all=$((sc_all + n))
        if ! shellcheck --severity=error -q "$f" 2>/dev/null; then
            echo "SHELLCHECK-ERROR: $f"
            shellcheck --severity=error "$f" 2>&1 | head -20
            sc_err=$((sc_err + 1))
        fi
    done < "$WORK/sh.list"
    [ "$sc_err" = 0 ] || fail=1
    echo "shellcheck: $sc_all finding(s) at warning+, $sc_err file(s) with errors"
else
    echo "shellcheck: not installed, skipped (apt install shellcheck)"
fi

if [ "$fail" = 0 ]; then
    echo "selfcheck: OK"
    exit 0
fi
echo "selfcheck: FAIL" >&2
exit 1
