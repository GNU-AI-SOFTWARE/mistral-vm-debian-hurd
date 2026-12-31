#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-boot-check.sh — phase 6.1: post-boot self-check of a GNU AI
# node.  Verifies that /db, /llm1..N, /orchestrate, /api and /web are
# mounted and answer, measures the boot duration, and writes a JSON
# report to /root/boot-report.json.  Exit 0 iff every check is green.
#
# Run inside the node (VM or real vsora-node):
#   BOOT_START=$(date +%s) sh /root/scripts/guest-boot-check.sh
#
# Environment:
#   BOOT_START     epoch seconds when the boot started (default: now)
#   N_LLM          expected /llm node count      (default: count mounted)
#   CHECK_FULL=1   also run `make check` in every /root/GNU-AI repo
#                  (slow; the default is the fast smoke below)
#   REPORT         report path                   (default /root/boot-report.json)

set -u

BOOT_START=${BOOT_START:-$(date +%s)}
N_LLM=${N_LLM:-0}
CHECK_FULL=${CHECK_FULL:-0}
REPORT=${REPORT:-/root/boot-report.json}
SRC=${SRC:-/root/src}
WORK=${WORK:-/root/GNU-AI}

say() { printf '%s\n' "$*"; }

# json_esc — escape a value interpolated into a JSON string inside the
# heredoc report below (backslash and double-quote would otherwise
# break the JSON or inject keys).
json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

mounted() {  # mounted <path>: 0 iff a translator is active on the node
    local p=$1

    settrans "$p" >/dev/null 2>&1
    [ $? -ne 0 ]    # query FAILS (EBUSY) when a translator is active
}

# --- /db answers a select ------------------------------------------------
DB_OK=false
if mounted /db; then
    printf '%s\n' '{"select": "runs", "limit": 1}' >> /db 2>/dev/null
    sleep 0.5
    if grep -q '"count"' /db 2>/dev/null; then
        DB_OK=true
    fi
fi

# --- /llm1..N mounted and answering --------------------------------------
LLM_UP=0
i=1
while [ -e "/llm$i" ]; do          # only existing placeholder files
    if mounted "/llm$i" && head -c 64 "/llm$i" 2>/dev/null | grep -q 'Neuron\|LLM'; then
        LLM_UP=$((LLM_UP + 1))
    fi
    i=$((i + 1))
done
[ "$N_LLM" -gt 0 ] || N_LLM=$((LLM_UP))
LLM_OK=false
[ "$LLM_UP" -gt 0 ] && [ "$LLM_UP" -ge "$N_LLM" ] && LLM_OK=true

# --- /orchestrate answers status -----------------------------------------
ORCH_OK=false
if mounted /orchestrate; then
    printf '%s\n' '{"command": "status"}' >> /orchestrate 2>/dev/null
    sleep 0.5
    if grep -q '"state"' /orchestrate 2>/dev/null; then
        ORCH_OK=true
    fi
fi

# --- /api and /web mounted ------------------------------------------------
API_OK=false
mounted /api && API_OK=true
WEB_OK=false
mounted /web && WEB_OK=true

# --- optional full `make check` on the node -------------------------------
CHECK="skipped"
if [ "$CHECK_FULL" = "1" ]; then
    CHECK="ok"
    for d in "$WORK"/*/; do
        [ -f "$d/Makefile" ] || continue
        (cd "$d" && make check >/dev/null 2>&1) || CHECK="failed:$d"
    done
fi

NOW=$(date +%s)
BOOT_SECONDS=$((NOW - BOOT_START))
[ "$BOOT_SECONDS" -lt 0 ] && BOOT_SECONDS=0

OK=true
$DB_OK || OK=false
$LLM_OK || OK=false
$ORCH_OK || OK=false
$API_OK || OK=false
$WEB_OK || OK=false
[ "$CHECK" = "ok" ] || [ "$CHECK" = "skipped" ] || OK=false
[ "$BOOT_SECONDS" -lt 60 ] || OK=false

mkdir -p "$(dirname "$REPORT")"
CHECK_JSON=$(json_esc "$CHECK")
case "$N_LLM" in ''|*[!0-9]*) N_LLM=0 ;; esac
cat > "$REPORT" <<EOF
{"ok": $OK, "boot_seconds": $BOOT_SECONDS, "boot_under_60s": $([ "$BOOT_SECONDS" -lt 60 ] && echo true || echo false), "db": $DB_OK, "llm_up": $LLM_UP, "llm_expected": $N_LLM, "orchestrate": $ORCH_OK, "api": $API_OK, "web": $WEB_OK, "check": "$CHECK_JSON", "checked_at": $NOW}
EOF

say "boot-check: ok=$OK boot=${BOOT_SECONDS}s db=$DB_OK llm=$LLM_UP/$N_LLM orchestrate=$ORCH_OK api=$API_OK web=$WEB_OK check=$CHECK"
say "report: $REPORT"
$OK && exit 0 || exit 1
