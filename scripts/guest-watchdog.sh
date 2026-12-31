#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-watchdog.sh — phase 6.2: node supervision.  Polls the critical
# translators every 2 s; a node whose settrans query SUCCEEDS (plain
# file) or whose read answers ESTALE is dead.  A dead node is:
#   1. journaled in /db as an incident (kind "node-dead") with the
#      detection delay;
#   2. remounted idempotently via guest-boot-translators.sh (the
#      orchestrator's crash recovery, phase 4.2, then re-executes the
#      interrupted runs — "runs redirigés");
#   3. reported through /root/watchdog-status.json.
# The Prometheus side is the orchestrator gauge gnuai_heartbeat_timestamp
# (alert: time() - gnuai_heartbeat_timestamp > 10).
#
#   guest-watchdog.sh            # daemon loop (2 s period)
#   guest-watchdog.sh --once     # one pass, prints a report, exit 0/1
#
# Environment: NODES (default "/db /orchestrate /api /web /llm1 /llm2"),
# WATCHDOG_PERIOD (default 2), STATUS (default /root/watchdog-status.json)

set -u
#
# ---------------------------------------------------------------------
#  NOTE DU DÉVELOPPEUR (style Delannoy)
# ---------------------------------------------------------------------
#  Rôle de ce script : surveiller les nœuds (/db, /orchestrate, /llm*),
#  journaliser les morts dans /db (avec spool local rejoué au prochain
#  boot si /db est indisponible) et remonter les nœuds morts via
#  guest-boot-translators.sh.
#
#  Piège corrigé (audit) : le remount doit passer la VRAIE taille de
#  flotte (N_LLM, défaut 32) — avec N_LLM=0, la boucle /llm1..N du
#  script de boot ne monte rien et les nœuds /llm morts restaient down.
# ---------------------------------------------------------------------

PERIOD=${WATCHDOG_PERIOD:-2}
STATUS=${STATUS:-/root/watchdog-status.json}
NODES=${NODES:-"/db /orchestrate /api /web /llm1 /llm2"}
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

say() { printf '%s\n' "$*"; }

# json_esc — escape a value interpolated into a JSON string inside the
# heredoc status report below (backslash and double-quote would break
# the JSON or inject keys).
json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

node_alive() {  # 0 iff a translator is active on the node
    local p=$1

    [ -e "$p" ] || return 1
    settrans "$p" >/dev/null 2>&1
    [ $? -ne 0 ]        # query fails (EBUSY) when a translator is active
}

journal_incident() {  # journal_incident <node> — kind carries the node path
    local node=$1
    # escape backslash FIRST, then the quote, so an existing \" cannot
    # become an escaped quote in the emitted JSON
    local esc=$(printf '%s' "$node" | sed 's/\\/\\\\/g; s/"/\\"/g')
    local line

    line="{\"table\": \"incidents\", \"row\": {\"run_id\": null, \"instance_id\": null, \"kind\": \"node-dead:$esc\"}}"
    # primary: /db; fallback: a local spool replayed on the next boot
    # (a dead /db must not lose the alert)
    printf '%s\n' "$line" >> /db 2>/dev/null \
        || printf '%s\n' "$(date +%s) $line" >> /root/watchdog-incidents.spool 2>/dev/null \
        || true
}

check_once() {  # returns number of dead nodes found this pass
    local dead=0 now0 now

    now0=$(date +%s)
    for n in $NODES; do
        if ! node_alive "$n"; then
            dead=$((dead + 1))
            now=$(date +%s)
            say "watchdog: DEAD $n (detected after $((now - now0))s of this pass)"
            journal_incident "$n"
        fi
    done
    if [ "$dead" -gt 0 ] && [ -x "$HERE/guest-boot-translators.sh" ]; then
        # idempotent remount; the orchestrator recovery (4.2) re-executes
        # the runs that were live when the node died
        # N_LLM must be the real fleet size: with 0 the boot script's
        # /llm1..N loop never runs and dead /llm nodes stay down
        BOOT_START="$now0" N_LLM="${N_LLM:-32}" sh "$HERE/guest-boot-translators.sh" \
            >/dev/null 2>&1 || true
    fi
    mkdir -p "$(dirname "$STATUS")"
    NODES_JSON=$(json_esc "$NODES")
    case "$PERIOD" in ''|*[!0-9]*) echo "guest-watchdog: bad PERIOD" >&2; PERIOD=60 ;; esac
    case "$dead" in ''|*[!0-9]*) dead=0 ;; esac
    cat > "$STATUS" <<EOF
{"checked_at": $(date +%s), "period_s": $PERIOD, "dead": $dead, "nodes": "$NODES_JSON"}
EOF
    return $dead
}

if [ "${1:-}" = "--once" ]; then
    check_once
    rc=$?
    dead=$rc
    if [ "$dead" = 0 ]; then
        say "watchdog --once: all nodes alive"
        exit 0
    fi
    say "watchdog --once: $dead dead node(s) handled"
    exit 1
fi

say "watchdog: watching [$NODES] every ${PERIOD}s (status: $STATUS)"
while :; do
    check_once || true
    sleep "$PERIOD"
done
