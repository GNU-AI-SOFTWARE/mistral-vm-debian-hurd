#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Ivanenka <claire@gnu-ai.org>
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
        # a query also fails (EBUSY) while a dying translator is still
        # attached: wait for it to let go before concluding "mounted"
        for i in 1 2 3 4 5; do
            sleep 1
            settrans "$path" >/dev/null 2>&1 && break
        done
        if ! settrans "$path" >/dev/null 2>&1; then
            say "  $path already mounted"
            return 0
        fi
    fi
    rm -f "$path" 2>/dev/null
    touch "$path" 2>/dev/null || { say "  $path: cannot create"; return 1; }
    setsid nohup sh -c "settrans -a '$path' '$bin' $*" >/dev/null 2>&1 &
    sleep 0.3
    if cat "$path" >/dev/null 2>&1; then
        say "  $path up"
    else
        say "  $path FAILED"
        return 1
    fi
}

say "== postgres"
pg_ctlcluster 19 main start 2>/dev/null || service postgresql start 2>/dev/null || true

say "== /db"
mount_node /db "$DB" "--conninfo dbname=gnuai"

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

# Phase 6.1: post-boot self-check -> /root/boot-report.json (exit code
# of the boot script becomes the check result when the script is present).
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -x "$here/guest-boot-check.sh" ]; then
    N_LLM="$N_LLM" BOOT_START="$BOOT_START" "$here/guest-boot-check.sh" || exit 1
fi
