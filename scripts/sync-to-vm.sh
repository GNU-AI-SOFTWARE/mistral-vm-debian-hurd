#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# sync-to-vm.sh — push the translator SOURCES of the host checkout to
# the running Hurd CI VM, so the guest `make check` always runs the
# same code as the host (stale guest sources are the classic cause of
# "passes on Linux, fails on Hurd" test runs).
#
#   scripts/sync-to-vm.sh [--build]
#
#   --build   after the sync, rebuild src/ in the guest and report.
#
# Environment:
#   HURD_VM_SSH     ssh target         (default root@127.0.0.1)
#   HURD_VM_PORT    ssh port           (default 2222)
#   HURD_VM_KEY     ssh private key    (default ~/.ssh/hurd_vm_ed25519)
#   HURD_VM_KNOWN_HOSTS  per-VM pinned known_hosts (default
#                        ~/.ssh/hurd_vm_known_hosts)
#   GNU_AI_DIR      host checkout root (default ~/GNU-AI)
#   HURD_VM_GNUAI   guest destination  (default /root/GNU-AI)
#
# Only sources are sent (src/ tests/ scripts/ docs/, minus build
# artifacts); the guest rebuilds binaries itself.

set -eu

BUILD=0
[ "${1:-}" = "--build" ] && BUILD=1

SSH_TARGET=${HURD_VM_SSH:-root@127.0.0.1}
PORT=${HURD_VM_PORT:-2222}
KEY=${HURD_VM_KEY:-$HOME/.ssh/hurd_vm_ed25519}
KNOWN_HOSTS=${HURD_VM_KNOWN_HOSTS:-$HOME/.ssh/hurd_vm_known_hosts}
SRC=${GNU_AI_DIR:-$HOME/GNU-AI}
DST=${HURD_VM_GNUAI:-/root/GNU-AI}

# These values are interpolated into remote command strings below and
# into the ssh argv: reject anything outside a safe charset instead of
# letting the environment inject shell metacharacters.
case $PORT in ''|*[!0-9]*) echo "sync-to-vm: bad HURD_VM_PORT '$PORT'" >&2; exit 1 ;; esac
case $KEY in ''|*[!A-Za-z0-9._/~-]*) echo "sync-to-vm: bad HURD_VM_KEY '$KEY'" >&2; exit 1 ;; esac
case $SSH_TARGET in ''|*[!A-Za-z0-9._@-]*) echo "sync-to-vm: bad HURD_VM_SSH '$SSH_TARGET'" >&2; exit 1 ;; esac
case $DST in ''|*[!A-Za-z0-9._/-]*) echo "sync-to-vm: bad HURD_VM_GNUAI '$DST'" >&2; exit 1 ;; esac
case $KNOWN_HOSTS in ''|*[!A-Za-z0-9._/~-]*) echo "sync-to-vm: bad HURD_VM_KNOWN_HOSTS '$KNOWN_HOSTS'" >&2; exit 1 ;; esac

# ssh options are passed as quoted single argv entries (never an
# unquoted $SSH_OPTS string: word splitting on it would be injection).
# Host keys are pinned in a dedicated per-VM known_hosts file with
# accept-new (first connect records the key, later changes are refused)
# — never StrictHostKeyChecking=no.
run_ssh() {
    ssh -i "$KEY" -p "$PORT" -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$KNOWN_HOSTS" -o ConnectTimeout=10 \
        "$SSH_TARGET" "$@"
}

REPOS="data-base-translator httpfs-translator inference-translator neuron-translator orchestrator-translator agent-translator GNU-AI-SOFTWARE"

[ -d "$SRC/orchestrator-translator" ] || {
    echo "no checkout in $SRC (set GNU_AI_DIR)" >&2; exit 1; }

run_ssh "mkdir -p $DST" >/dev/null

for repo in $REPOS; do
    [ -d "$SRC/$repo" ] || continue
    echo "== $repo"
    # whole repo, minus VCS and build artifacts: headers may live in
    # include/ or anywhere else, so a partial sync goes stale
    (cd "$SRC/$repo" && tar cf - \
        --exclude='.git' --exclude='*.o' --exclude='*.a' --exclude='*.log' \
        --exclude='sigmoid-neuron-translator' --exclude='orchestrator-translator' \
        --exclude='db-translator' --exclude='gnuai-api-translator' \
        --exclude='httpfs-translator' --exclude='inference-translator' \
        --exclude='agent-translator' \
        --exclude='gnuai-api' --exclude='inference' --exclude='httpfs' \
        --exclude='db-translator-repl' --exclude='orchestrator-translator-repl' \
        --exclude='test_model' --exclude='test_regressions' --exclude='test_slice' \
        --exclude='test_llm' --exclude='fuzz_nn' --exclude='fuzz_cmd' \
        --exclude='fuzz_llm' \
        --exclude='.deps' --exclude='autom4te.cache' --exclude='__pycache__' \
        --exclude='config.status' --exclude='config.h' --exclude='config.log' \
        --exclude='stamp-h1' \
        . 2>/dev/null) \
        | run_ssh "mkdir -p $DST/$repo && tar xf - -C $DST/$repo"
done

# regenerate the guest Makefiles from the fresh Makefile.in
run_ssh \
    "export TMPDIR=/home/claire/tmp; for r in $REPOS; do [ -d $DST/\$r ] && (cd $DST/\$r && ./config.status >/dev/null 2>&1 || true); done" \
    >/dev/null 2>&1 || true

if [ "$BUILD" = 1 ]; then
    run_ssh \
        "export TMPDIR=/home/claire/tmp; for r in $REPOS; do [ -d $DST/\$r ] && (cd $DST/\$r && make -C src >/dev/null 2>&1 && echo \"built: \$r\" || echo \"BUILD FAIL: \$r\"); done"
fi

echo "sync-to-vm: OK ($REPOS -> $SSH_TARGET:$DST)"
