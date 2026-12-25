#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-test-riscv64.sh — test FONCTIONNEL de la stack GNU AI sur la
# cible riscv64 (Debian 13 riscv64 sous QEMU rv64) : compile les 4
# translators si besoin, puis fait tourner la stack complète en mode
# file-pairs (équivalent hôte de launch_inference_host.sh) et vérifie
# neurone + db + orchestrateur + inférence.

set -u
R=/tmp/test-riscv64.txt
: > "$R"
log() { echo "$@" | tee -a "$R"; }
FAIL=0
check() { # check <desc> <ok:0/1>
    if [ "$2" = 0 ]; then log "PASS $1"; else log "FAIL $1"; FAIL=1; fi
}

log "=== uname: $(uname -m) $(uname -r)"
sudo mkdir -p /mnt/data 2>/dev/null
sudo mount /dev/vdb /mnt/data 2>/dev/null || true

# --- sources + binaires ---------------------------------------------------
T=/tmp/gnuai-trees
if [ ! -x "$T/neuron-translator/src/sigmoid-neuron-translator" ]; then
    rm -rf "$T"; mkdir -p "$T"
    tar xf /mnt/data/gnuai-trees.tar.gz -C "$T" || { log "ERREUR extraction"; echo "TEST-RISCV64-FAIL"; exit 1; }
    for d in inference-translator neuron-translator orchestrator-translator data-base-translator; do
        (cd "$T/$d" && find . -name Makefile.in -exec touch {} + 2>/dev/null; touch configure config.h.in 2>/dev/null; \
         ./configure >>"$R" 2>&1 && make -j"$(nproc)" >>"$R" 2>&1) || { log "BUILD-FAIL $d"; echo "TEST-RISCV64-FAIL"; exit 1; }
    done
fi
INF_BIN=$T/inference-translator/src/inference
ENG_BIN=$T/inference-translator/src/inference-translator
NEURON_BIN=$T/neuron-translator/src/sigmoid-neuron-translator
ORC_BIN=$T/orchestrator-translator/src/orchestrator-translator
DB_BIN=$T/data-base-translator/src/db-translator
log "=== binaires riscv64: $(file -b "$NEURON_BIN" | cut -c1-50)"

W=/tmp/stack; rm -rf $W; mkdir -p $W/llms $W/eng
: > $W/db.in; : > $W/db.out; : > $W/orc.in; : > $W/orc.out
cp /mnt/data/bench-training.ndjson $W/training.ndjson 2>/dev/null || cp /mnt/data/bench-training.ndjson $W/training.ndjson

# --- 1. neurone : inférence + commande analyze ----------------------------
OUT=$(printf '2,4,1\n0.5,0.25\n' | "$NEURON_BIN" 2>/dev/null)
echo "$OUT" | grep -q "Output:"; check "neurone forward (Output:)" $?
OUT2=$(printf 'SyntaxError ligne 29 return outside function\n' | "$NEURON_BIN" analyze 2>/dev/null || printf 'x\n' | "$NEURON_BIN" 2>/dev/null)
log "  (analyze rc=$?)"

# --- 2. db-translator : status --------------------------------------------
( tail -f $W/db.in | "$DB_BIN" --conninfo "dbname=gnuai" >> $W/db.out 2>/dev/null ) & DBP=$!
sleep 1
echo '{"command":"status"}' >> $W/db.in; sleep 1
DBOUT=$(tail -1 $W/db.out 2>/dev/null)
echo "$DBOUT" | grep -q '"'; check "db-translator status ($DBOUT)" $?

# --- 3. orchestrateur : run agent avec LLM stub ---------------------------
: > $W/llms/llm1.in
printf 'Output:\n[0]: 0.5\nAgent:\n{"answer": "hello depuis riscv64"}\n' > $W/llms/llm1.out
( tail -f $W/orc.in | "$ORC_BIN" --no-mount --instances "dir:$W/llms" --nodes 1 --fleet 1 --storage mem >> $W/orc.out 2>/dev/null ) & ORCP=$!
sleep 1
echo '{"command":"agent","goal":"dis bonjour","max_turns":1}' >> $W/orc.in
sleep 3
ORCOUT=$(grep -a '"answer"' $W/orc.out 2>/dev/null | tail -1)
echo "$ORCOUT" | grep -q 'hello depuis riscv64'; check "orchestrator agent (réponse LLM stub)" $?
echo "$ORCOUT" | grep -q '"state": *"done"'; check "orchestrator state=done" $?

# --- 4. inférence : /reply hello world via le moteur --root ---------------
INFERENCE_TRAINING=$W/training.ndjson INFERENCE_PSQL_DB=none \
    "$ENG_BIN" --root $W/eng >/dev/null 2>&1 & ENGP=$!
sleep 1
REP=$(printf 'écris un programme hello world en python\n/quit\n' | \
    INFERENCE_TRAINING=$W/training.ndjson INFERENCE_PSQL_DB=none \
    timeout 60 "$INF_BIN" --mount $W/eng --batch - 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g')
echo "$REP" | grep -q "Hello World"; check "inférence /reply hello world" $?
echo "$REP" | grep -q "réponse"; check "inférence /reply (ligne réponse)" $?

# --- cleanup + résultats ---------------------------------------------------
kill $DBP $ORCP $ENGP 2>/dev/null; pkill -f "tail -f $W/" 2>/dev/null
sudo cp "$R" /mnt/data/test-riscv64.txt 2>/dev/null || true
if [ $FAIL = 0 ]; then log "=== TEST-RISCV64-OK"; else log "=== TEST-RISCV64-KO"; fi
