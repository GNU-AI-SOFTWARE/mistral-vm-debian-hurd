#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-hello-world.sh — fait tourner GNU AI ET ses translators sur
# vrai GNU/Hurd, puis génère un « hello world » en Python à travers la
# chaîne complète : /inference (prompt) -> /orchestrate (agent) ->
# /llm<N> (neurones) -> résultat agrégé.
#
#   # hôte : packager les 4 arbres (avec configure pré-généré) et injecter
#   tar czf /tmp/gnuai-trees.tar.gz -C ~/GNU-AI \
#       inference-translator neuron-translator orchestrator-translator \
#       data-base-translator --exclude=.git
#   ./inject-src.sh /tmp/gnuai-trees.tar.gz
#   python3 hurd_vm.py debian-hurd-amd64-20260314.img guest-hello-world.sh --ram 2G

set -eu
cd /root

# --- dépaqueter les translators -----------------------------------------
rm -rf gnuai-trees && mkdir gnuai-trees
if [ -f gnuai-trees.tar.gz ]; then
    tar xf gnuai-trees.tar.gz -C gnuai-trees
else
    echo "no /root/gnuai-trees.tar.gz (inject-src.sh first)" >&2
    exit 1
fi
T=/root/gnuai-trees   # chemins ABSOLUS : settrans démarre le translator hors du cwd

# --- TOUJOURS recompiler dans le guest ------------------------------------
# Les binaires copiés du tarball sont des ELF Linux (interpréteur
# /lib64/ld-linux absent sur Hurd -> ENOENT « No such file or directory »).
for d in inference-translator neuron-translator orchestrator-translator data-base-translator; do
    echo "=== build $d"
    (cd "$T/$d" \
     && find . -name Makefile.in -exec touch {} + 2>/dev/null; touch configure config.h.in 2>/dev/null; \
     ./configure >/root/build-$d.log 2>&1 && make -j2 -C src >>/root/build-$d.log 2>&1) \
        || { echo "build failed: $d (voir /root/build-$d.log)" >&2; tail -25 "/root/build-$d.log" >&2 2>/dev/null; exit 1; }
done
INF_BIN=$T/inference-translator/src/inference-translator
NEURON_BIN=$T/neuron-translator/src/sigmoid-neuron-translator
ORC_BIN=$T/orchestrator-translator/src/orchestrator-translator
DB_BIN=$T/data-base-translator/src/db-translator
for b in "$INF_BIN" "$NEURON_BIN" "$ORC_BIN" "$DB_BIN"; do
    [ -x "$b" ] || { echo "binaire absent: $b" >&2; exit 1; }
done
echo "=== binaires prêts: $(basename "$INF_BIN") $(basename "$NEURON_BIN") $(basename "$ORC_BIN") $(basename "$DB_BIN")"

# --- monter les translators (un nœud = un translator) -------------------
# nettoyage bavard : un run précédent peut avoir laissé un enregistrement
# de translator persistant sur ces nœuds (stat -> EACCES au mkdir).
for n in /db /orchestrate /inference /llm1 /llm2; do
    settrans -g "$n" || echo "settrans -g $n: rc=$? (ignoré)"
    [ -e "$n" ] || mkdir -p "$n" 2>/dev/null || echo "mkdir $n: rc=$? (ignoré)"
done
ls -ld /db /orchestrate /inference /llm1 /llm2 2>&1 | head -8

# /db : PostgreSQL si disponible, sinon le translator tourne en mode
# mémoire (sans libpq il reste compilable et honnête — storage.c).
STORAGE=mem
settrans -a /db "$DB_BIN" --conninfo "dbname=gnuai host=/var/run/postgresql" || echo "settrans /db: rc=$?"
if command -v pg_ctlcluster >/dev/null 2>&1; then
    pg_ctlcluster 13 main start 2>/dev/null || true
    if sudo -u postgres psql -lqt 2>/dev/null | grep -qw gnuai; then
        STORAGE=db:/db
    fi
fi
echo "=== storage=$STORAGE"
echo "=== /db/status: $(cat /db/status 2>/dev/null || echo illisible)"

# /llm1 et /llm2 montés AVANT l'orchestrateur : son moteur s'initialise
# en ouvrant les instances node:/llm, il lui faut des nœuds vivants.
settrans -a /llm1 "$NEURON_BIN"
settrans -a /llm2 "$NEURON_BIN"
sleep 1

# /inference : le nœud d'interface
settrans -a /inference "$INF_BIN"
sleep 1

# /orchestrate : orchestrateur + scheduler des neurones /llm<N>
# (--no-mount : /llm1 et /llm2 sont déjà montés à la main ci-dessus)
settrans -a /orchestrate "$ORC_BIN" --storage "$STORAGE" \
    --instances node:/llm --neuron "$NEURON_BIN" --no-mount
sleep 1
echo "=== nœuds montés: /db /orchestrate /inference /llm1 /llm2"
cat /orchestrate/status 2>/dev/null | head -3 || echo "status illisible (rc=$?)"

# --- 1. hello world via le neurone (topologie 2,4,1) -------------------
echo "2,4,1" > /llm1
echo "0.5,0.25" > /llm1
echo "=== neurone /llm1 (sortie):"
cat /llm1 | sed -n '/Output:/,$p' | head -6

# --- 2. hello world via GNU AI complet : prompt -> /inference -> run ---
PROMPT="écris un programme hello world en python"
echo "$PROMPT" > /inference/prompt
echo "=== /inference/request:"
cat /inference/request; echo
# attendre la réponse du run sur /inference/result (jusqu'à 60 s)
RES=""
for i in $(seq 1 60); do
    sleep 1
    CUR=$(cat /inference/result 2>/dev/null || true)
    case "$CUR" in *'"empty"'*|"") ;; *) RES="$CUR"; break ;; esac
done
echo "=== /inference/result (réponse GNU AI):"
if [ -n "$RES" ]; then echo "$RES"; else cat /inference/result 2>/dev/null || echo "(result vide)"; fi
echo "=== /inference/status: $(cat /inference/status 2>/dev/null || echo illisible)"

# agent world-agent sur l'orchestrateur : la réponse JSON contient "answer"
# NB: /orchestrate est un nœud netfs dont la RACINE (ORC_DIR) est le canal
# de commande : on y écrit en append (>>, pas > : O_CREAT sur un
# répertoire netfs -> EROFS), et on lit la réponse dans /orchestrate/result.
echo '{"command":"agent","goal":"écris un programme hello world en python","max_turns":4}' >> /orchestrate
# la réponse revient sur la racine (slot partagé), on attend qu'elle change
ANS=""
for i in $(seq 1 20); do
    sleep 1
    CUR=$(cat /orchestrate 2>/dev/null || true)
    case "$CUR" in *'"empty"'*|"") ;; *) ANS="$CUR"; break ;; esac
done
echo "=== réponse /orchestrate (agent):"
if [ -n "$ANS" ]; then echo "$ANS"; else cat /orchestrate 2>/dev/null || echo "(vide)"; fi
echo
echo "=== statut /orchestrate/status:"
cat /orchestrate/status; echo

# --- 3. le client interactif en batch --------------------------------
printf '%s\n/quit\n' "$PROMPT" | "$T/inference-translator/src/inference" \
    --mount /inference --db /db --orchestrate /orchestrate --batch - \
    > /root/batch-client.log 2>&1 || true
echo "=== client batch (extrait):"
grep -a -i "réponse\|hello\|answer\|run_id\|state" /root/batch-client.log | head -8 || true

# --- démontage propre ----------------------------------------------------
settrans -g /inference /orchestrate /llm1 /llm2 /db 2>/dev/null || true
echo "GUEST-HELLO-WORLD-OK"
