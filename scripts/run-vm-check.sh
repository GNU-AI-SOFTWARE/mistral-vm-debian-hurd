#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# run-vm-check.sh — run the FULL test suites on the Hurd VM so the
# VM-gated e2e tests (which SKIP with exit 77 on a Linux host) actually
# execute: sync sources, rebuild, mount the translators, then
# `make check` in every repo with GNUAI_VM_TEST=1.
#
# usage: scripts/run-vm-check.sh [--no-build]
# env:   HURD_VM_SSH / HURD_VM_PORT / HURD_VM_KEY / HURD_VM_KNOWN_HOSTS
#        (like sync-to-vm.sh)
#        N_LLM (default 32)

set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SSH_TARGET=${HURD_VM_SSH:-root@127.0.0.1}
PORT=${HURD_VM_PORT:-2222}
KEY=${HURD_VM_KEY:-$HOME/.ssh/hurd_vm_ed25519}
KNOWN_HOSTS=${HURD_VM_KNOWN_HOSTS:-$HOME/.ssh/hurd_vm_known_hosts}
N_LLM=${N_LLM:-32}
# Validate the environment before any of it is interpolated into the
# ssh argv or into a remote command string (anti command-injection).
case $PORT in ''|*[!0-9]*) echo "run-vm-check: bad HURD_VM_PORT '$PORT'" >&2; exit 1 ;; esac
case $KEY in ''|*[!A-Za-z0-9._/~-]*) echo "run-vm-check: bad HURD_VM_KEY '$KEY'" >&2; exit 1 ;; esac
case $SSH_TARGET in ''|*[!A-Za-z0-9._@-]*) echo "run-vm-check: bad HURD_VM_SSH '$SSH_TARGET'" >&2; exit 1 ;; esac
case $N_LLM in ''|*[!0-9]*) echo "run-vm-check: bad N_LLM '$N_LLM'" >&2; exit 1 ;; esac
case $KNOWN_HOSTS in ''|*[!A-Za-z0-9._/~-]*) echo "run-vm-check: bad HURD_VM_KNOWN_HOSTS '$KNOWN_HOSTS'" >&2; exit 1 ;; esac
# ssh/scp options are passed as quoted single argv entries (never an
# unquoted $SSH string: word splitting on it would be injection).
# Host keys are pinned in a dedicated per-VM known_hosts file with
# accept-new (first connect records the key, later changes are refused)
# — never StrictHostKeyChecking=no.
run_ssh() {
    ssh -i "$KEY" -p "$PORT" -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$KNOWN_HOSTS" -o ConnectTimeout=20 \
        "$SSH_TARGET" "$@"
}

BUILD=1
[ "${1:-}" = "--no-build" ] && BUILD=0

if [ "$BUILD" = 1 ]; then
    sh "$HERE/sync-to-vm.sh" --build
else
    sh "$HERE/sync-to-vm.sh"
fi

run_ssh "export TMPDIR=/home/claire/tmp LC_ALL=C; \
  su postgres -c '/usr/lib/postgresql/19/bin/pg_ctl -D /var/lib/postgresql/data -l /tmp/pg.log -o \"-c listen_addresses=127.0.0.1\" start' >/dev/null 2>&1 || true; \
  sleep 2; \
  mount1() { p=\$1; b=\$2; shift 2; settrans -g \$p 2>/dev/null; [ -e \$p ] || touch \$p; if settrans \$p >/dev/null 2>&1; then rm -f \$p; touch \$p; setsid nohup sh -c \"settrans -a \$p \$b \$*\" >/dev/null 2>&1 & sleep 0.4; fi; }; \
  mount1 /db /root/src/data-base-translator/src/db-translator --conninfo dbname=gnuai; \
  i=1; while [ \$i -le $N_LLM ]; do mount1 /llm\$i /root/src/neuron-translator/src/sigmoid-neuron-translator; i=\$((i+1)); done; \
  mount1 /orchestrate /root/src/orchestrator-translator/src/orchestrator-translator --storage db:/db --instances node:/llm --neuron /root/src/neuron-translator/src/sigmoid-neuron-translator --no-mount --nodes 4 --fleet $N_LLM --min-instances 4 --idle-timeout 60; \
  cp /root/GNU-AI/neuron-translator/src/sigmoid-neuron-translator /root/src/neuron-translator/src/ 2>/dev/null; \
  cp /root/GNU-AI/orchestrator-translator/src/orchestrator-translator /root/src/orchestrator-translator/src/ 2>/dev/null; \
  cp /root/GNU-AI/data-base-translator/src/db-translator /root/src/data-base-translator/src/ 2>/dev/null; \
  chmod +x /root/src/*/src/*-translator 2>/dev/null; \
  sleep 3; echo VM_READY"

# On the VM, run the e2e tests that SKIP (exit 77) on a Linux host:
# those are the whole point of this script.  The full `make check` is
# meant for the host (the fuzz/transformer tests are far too slow under
# QEMU); pass --full to run everything on the VM anyway.
if [ "${1:-}" = "--full" ]; then
    run_ssh "export TMPDIR=/home/claire/tmp LC_ALL=C GNUAI_VM_TEST=1; \
      cd /root/GNU-AI; \
      for r in neuron-translator orchestrator-translator data-base-translator httpfs-translator inference-translator; do \
        (cd \$r && echo \"== \$r\" && make check 2>&1 | grep -E '^# (PASS|FAIL|SKIP|ERROR):' | tr '\n' ' '; echo); \
      done"
else
    # one e2e at a time, with dead /llm nodes remounted in between:
    # back-to-back runs under QEMU load used to kill translator nodes
    # (chaos report: heavy load degrades the VM) and flake the tests
    for t in test_queue_e2e.sh test_autoscale_e2e.sh test_canary_e2e.sh \
             test_autolearn_e2e.sh test_multinode_e2e.sh test_shard_llm_e2e.sh \
             test_shard_big_e2e.sh test_agent_e2e.sh; do
        run_ssh "export TMPDIR=/home/claire/tmp LC_ALL=C; \
          i=1; while [ \$i -le $N_LLM ]; do \
            if settrans /llm\$i >/dev/null 2>&1; then \
              rm -f /llm\$i; touch /llm\$i; \
              setsid nohup sh -c 'settrans -a /llm\$i /root/src/neuron-translator/src/sigmoid-neuron-translator' >/dev/null 2>&1 & \
            fi; i=\$((i+1)); \
          done; sleep 2" >/dev/null 2>&1
        run_ssh "export TMPDIR=/home/claire/tmp LC_ALL=C GNUAI_VM_TEST=1; \
          cd /root/GNU-AI/orchestrator-translator && make check TESTS='$t' 2>&1 | grep -E '^(PASS|FAIL|SKIP):' | head -1"
    done
    run_ssh "export TMPDIR=/home/claire/tmp LC_ALL=C GNUAI_VM_TEST=1; \
      cd /root/GNU-AI/data-base-translator && make check TESTS='test_curate_e2e.sh' 2>&1 | grep -E '^(PASS|FAIL|SKIP):' | head -1"
    run_ssh "export TMPDIR=/home/claire/tmp LC_ALL=C GNUAI_VM_TEST=1; \
      cd /root/GNU-AI/httpfs-translator && make check TESTS='test_api_e2e.sh' 2>&1 | grep -E '^(PASS|FAIL|SKIP):' | head -1"
fi
