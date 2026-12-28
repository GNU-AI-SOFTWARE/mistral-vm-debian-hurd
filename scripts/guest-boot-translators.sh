#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-boot-translators.sh — boot the whole GNU AI translator fleet on
# the Hurd VM (phase C3): /db, /llm1..32, /orchestrate, /api, /web.
# Idempotent: already-mounted nodes are left alone.  Run inside the VM:
#
#   sh /root/scripts/guest-boot-translators.sh            # defaults below
#
# Environment:
#   N_LLM        number of /llm nodes     (default 32)
#   SRC          deployed source root      (default /root/src)
#   WORK         build root in the guest   (default /root/GNU-AI)
#
# Mounts are started with setsid+nohup so they survive the ssh session
# that launched this script.

set -u
#
# ---------------------------------------------------------------------
#  NOTE DU DÉVELOPPEUR (style Delannoy)
# ---------------------------------------------------------------------
#  Rôle de ce script : monter les traducteurs sur la VM Hurd au boot
#  (/db, /llm1..N, /orchestrate, /api, /web) et rejouer le spool du
#  watchdog dans /db une fois celui-ci disponible.
#
#  Piège corrigé (audit) : le test « le nœud est-il up ? » ne doit PAS
#  être un `cat` du fichier (un placeholder vide répond succès = faux
#  positif) mais une REQUÊTE settrans, qui échoue avec EBUSY précisément
#  quand un traducteur est attaché au nœud.
# ---------------------------------------------------------------------
set -u

# Phase 6.1: boot duration is measured from here and reported by
# guest-boot-check.sh at the end of the boot.
BOOT_START=${BOOT_START:-$(date +%s)}
export BOOT_START

N_LLM=${N_LLM:-32}
SRC=${SRC:-/root/src}
WORK=${WORK:-/root/GNU-AI}

NEURON="$SRC/neuron-translator/src/sigmoid-neuron-translator"
ORCH="$SRC/orchestrator-translator/src/orchestrator-translator"
DB="$SRC/data-base-translator/src/db-translator"
API="$SRC/httpfs-translator/src/gnuai-api-translator"
HTTPFS="$SRC/httpfs-translator/src/httpfs-translator"

say() { printf '%s\n' "$*"; }

mount_node() { # mount_node <path> <binary> [args...]
    path=$1; bin=$2; shift 2
    # A query `settrans <node>` FAILS with EBUSY when a translator is
    # active and succeeds (empty) when the node is a plain file — so
    # "query fails" means "already mounted".  The placeholder file is
    # created FIRST: on a fresh image it does not exist yet and a query
    # on a missing path also fails (ENOENT), which would be mistaken
    # for "already mounted" (phase 6.1 fix).  An existing file is left
    # alone — touch on an ACTIVE translator fails and must not be fatal.
    [ -e "$path" ] || touch "$path" 2>/dev/null \
        || { say "  $path: cannot create"; return 1; }
    if ! settrans "$path" >/dev/null 2>&1; then
        say "  $path already mounted"
        return 0
    fi
    rm -f "$path" 2>/dev/null
    touch "$path" 2>/dev/null || { say "  $path: cannot create"; return 1; }
    # no sh -c with interpolated strings: a quote in $path/$bin/$* would
    # break out of the quoting and inject commands into the guest shell
    setsid nohup settrans -a "$path" "$bin" "$@" >/dev/null 2>&1 &
    # wait for the attach: a settrans query fails with EBUSY exactly when
    # a translator is active on the node (cat on an empty placeholder
    # file would succeed and report a false "up")
    up=0
    t=0
    while [ "$t" -lt 10 ]; do
        out=$(settrans "$path" 2>&1)
        case "$out" in
            *[Bb]usy*) up=1; break ;;
        esac
        sleep 0.3
        t=$((t + 1))
    done
    if [ "$up" = 1 ]; then
        say "  $path up"
    else
        say "  $path FAILED"
        return 1
    fi
}

# replay the watchdog spool (incidents journaled while /db was dead)
replay_spool() {
    spool=/root/watchdog-incidents.spool
    [ -s "$spool" ] || return 0
    if [ -w /db ]; then
        say "== replaying watchdog spool ($(wc -l < "$spool") incidents)"
        while IFS= read -r line; do
            case "$line" in
                *'{'*) printf '%s\n' "${line#* }" >> /db 2>/dev/null || true ;;
            esac
        done < "$spool"
        : > "$spool"
    fi
}

say "== postgres"
pg_ctlcluster 19 main start 2>/dev/null || service postgresql start 2>/dev/null || true

say "== /db"
mount_node /db "$DB" "--conninfo dbname=gnuai"
replay_spool

say "== /llm1..$N_LLM"
i=1
while [ "$i" -le "$N_LLM" ]; do
    mount_node "/llm$i" "$NEURON" || true
    i=$((i + 1))
done

say "== /orchestrate"
# --no-mount: /llm1..N are mounted above, the orchestrator must reuse
# them (settrans -a on an active node fails EBUSY -> "invalid": "instances").
mount_node /orchestrate "$ORCH" "--storage db:/db --instances node:/llm --neuron $NEURON --no-mount --nodes ${NODES:-4} --fleet ${N_LLM:-32} --min-instances ${MIN_LLM:-4} --idle-timeout ${IDLE_TIMEOUT:-60}"

say "== /api"
mount_node /api "$API" "--orchestrate /orchestrate --db /db"

say "== /web"
# httpfs requires a URL argument (it dies silently without one, phase
# 6.1 fix); WEB_URL is overridable per node image.
[ -x "$HTTPFS" ] && mount_node /web "$HTTPFS" "${WEB_URL:-https://project.gnu-ai.org/}" \
    || say "  (no httpfs binary, skipped)"

say "boot done: $(ls -d /llm* 2>/dev/null | grep -c '^/llm[0-9]*$') /llm nodes"

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

# Rapport chaos 2026-12-08 : le watchdog documenté n'était jamais
# déployé sur la VM -> aucun incident node-dead, aucun remount auto.
# On le démarre ici, une seule fois (pgrep), en arrière-plan.
if [ -x "$here/guest-watchdog.sh" ]; then
    if ! pgrep -f guest-watchdog.sh >/dev/null 2>&1; then
        say "== starting watchdog (N_LLM=$N_LLM)"
        N_LLM="$N_LLM" setsid nohup sh "$here/guest-watchdog.sh" \
            >/root/watchdog.log 2>&1 &
    fi
fi

# Phase 6.1: post-boot self-check -> /root/boot-report.json (exit code
# of the boot script becomes the check result when the script is present).
if [ -x "$here/guest-boot-check.sh" ]; then
    N_LLM="$N_LLM" BOOT_START="$BOOT_START" "$here/guest-boot-check.sh" || exit 1
fi
