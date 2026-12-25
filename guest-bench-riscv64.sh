#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-bench-riscv64.sh — compile les 4 translators GNU AI dans la VM
# Debian 13 riscv64 (QEMU rv64) et lance des benchmarks (build + runtime).
# Le tarball des sources arrive via le disque de données /dev/vdb.

set -u
R=/tmp/bench-riscv64.txt
: > "$R"
log() { echo "$@" | tee -a "$R"; }

log "=== uname: $(uname -a)"
log "=== cpu: $(grep -m1 'model name\|hart' /proc/cpuinfo 2>/dev/null | cut -c1-80) $(nproc) cores"
log "=== date: $(date -u)"

# --- outils de build -----------------------------------------------------
if ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; then
    log "--- apt-get install gcc make (network user-mode)"
    sudo apt-get update -qq >>"$R" 2>&1
    sudo apt-get install -y -qq gcc make >>"$R" 2>&1
fi
log "gcc: $(gcc --version | head -1)"
log "make: $(make --version | head -1)"

# --- sources -------------------------------------------------------------
sudo mkdir -p /mnt/data 2>/dev/null
sudo mount /dev/vdb /mnt/data 2>/dev/null || true
mkdir -p /tmp/gnuai-trees
if [ -f /mnt/data/gnuai-trees.tar.gz ]; then
    tar xf /mnt/data/gnuai-trees.tar.gz -C /tmp/gnuai-trees
else
    log "ERREUR: /mnt/data/gnuai-trees.tar.gz absent"
    echo "BENCH-RISCV64-FAIL"; exit 1
fi
T=/tmp/gnuai-trees

# --- benchmark 1 : compilation des 4 arbres ------------------------------
for d in inference-translator neuron-translator orchestrator-translator data-base-translator; do
    log "--- build $d"
    (cd "$T/$d" \
     && find . -name Makefile.in -exec touch {} + 2>/dev/null; touch configure config.h.in 2>/dev/null; \
     S=$(date +%s.%N); ./configure >>"$R" 2>&1 && make -j"$(nproc)" >>"$R" 2>&1; rc=$?; \
     E=$(date +%s.%N); log "BUILD $d rc=$rc temps=$(echo "$E - $S" | bc)s") \
        || { log "BUILD-FAIL $d"; echo "BENCH-RISCV64-FAIL"; exit 1; }
done

INF_BIN=$T/inference-translator/src/inference-translator
ENG_BIN=$INF_BIN
CLIENT=$T/inference-translator/src/inference
NEURON_BIN=$T/neuron-translator/src/sigmoid-neuron-translator
ORC_BIN=$T/orchestrator-translator/src/orchestrator-translator
DB_BIN=$T/data-base-translator/src/db-translator
for b in "$CLIENT" "$NEURON_BIN" "$ORC_BIN" "$DB_BIN"; do
    [ -x "$b" ] || { log "binaire absent: $b"; echo "BENCH-RISCV64-FAIL"; exit 1; }
done
log "=== binaires OK (ELF $(file -b "$NEURON_BIN" | cut -c1-60))"

# --- benchmark 2 : neurone sigmoïde, 500 inférences ----------------------
N=500
S=$(date +%s.%N)
i=0; while [ $i -lt $N ]; do echo "0.5,0.25,0.75"; i=$((i+1)); done | "$NEURON_BIN" >/dev/null 2>&1
E=$(date +%s.%N)
log "BENCH neurone: $N inférences en $(echo "$E - $S" | bc)s = $(echo "scale=1; $N / ($E - $S)" | bc) inf/s"

# --- benchmark 3 : db-translator, 500 commandes status -------------------
S=$(date +%s.%N)
i=0; while [ $i -lt $N ]; do echo '{"command":"status"}'; i=$((i+1)); done | "$DB_BIN" >/dev/null 2>&1
E=$(date +%s.%N)
log "BENCH db-translator: $N commandes en $(echo "$E - $S" | bc)s = $(echo "scale=1; $N / ($E - $S)" | bc) cmd/s"

# --- benchmark 4 : orchestrateur, 20 runs --------------------------------
W=/tmp/orc-bench; rm -rf $W; mkdir -p $W/llms
: > $W/llms/llm1.in
printf 'Output:\n[0]: 0.5\nAgent:\n{"answer": "ok"}\n' > $W/llms/llm1.out
( tail -f $W/orc.in 2>/dev/null | "$ORC_BIN" --no-mount --instances "dir:$W/llms" --nodes 1 --fleet 1 --storage mem > $W/orc.out 2>/dev/null ) &
ORCPID=$!
: > $W/orc.in
S=$(date +%s.%N)
i=0; while [ $i -lt 20 ]; do
    echo '{"command":"agent","goal":"test","max_turns":1}' >> $W/orc.in
    sleep 0.2; i=$((i+1))
done
E=$(date +%s.%N)
kill $ORCPID 2>/dev/null; pkill -f "tail -f $W/orc.in" 2>/dev/null
log "BENCH orchestrator: 20 agent runs en $(echo "$E - $S" | bc)s = $(echo "scale=1; 20 / ($E - $S)" | bc) runs/s"
log "  dernière réponse: $(tail -1 $W/orc.out 2>/dev/null | cut -c1-120)"

# --- benchmark 5 : moteur inférence, 20 /reply ----------------------------
mkdir -p $W/eng
"$ENG_BIN" --root "$W/eng" >/dev/null 2>&1 &
ENGPID=$!
sleep 1
S=$(date +%s.%N)
i=0; while [ $i -lt 20 ]; do
    printf 'bonjour\n/quit\n' | "$CLIENT" --mount "$W/eng" --batch - >/dev/null 2>&1
    i=$((i+1))
done
E=$(date +%s.%N)
kill $ENGPID 2>/dev/null
log "BENCH inference /reply: 20 requêtes en $(echo "$E - $S" | bc)s = $(echo "scale=1; 20 / ($E - $S)" | bc) req/s"

# --- results sur le disque de données (récupérable via debugfs) ----------
sudo cp "$R" /mnt/data/bench-riscv64.txt 2>/dev/null || cp "$R" /mnt/data/bench-riscv64.txt 2>/dev/null || true
log "=== BENCH-RISCV64-DONE"
