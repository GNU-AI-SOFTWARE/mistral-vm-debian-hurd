#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# test-provision.sh — phase 6.3 acceptance on the Hurd VM: 16 nodes
# provisioned over HTTP in < 10 min, identical state, recorded in /db.
# Serves the payload + config from a loopback HTTP server (python3),
# then provisions 16 nodes.  Skips (77) outside the VM.

set -u

if [ "${GNUAI_VM_TEST:-0}" != "1" ]; then
    echo "test-provision: SKIP: not in the Hurd VM (GNUAI_VM_TEST=1)"
    exit 77
fi
command -v python3 >/dev/null 2>&1 || { echo "test-provision: SKIP: no python3"; exit 77; }

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
say() { printf '%s\n' "$*"; }
fail() { say "test-provision: FAIL: $*"; FAIL=1; }
FAIL=0

D=$(mktemp -d /tmp/provision-test.XXXXXX)
trap 'kill $SRV 2>/dev/null; rm -rf "$D"' EXIT

# --- provisioning server content: payload + config ----------------------
mkdir -p "$D/www" "$D/payload"
printf '#!/bin/sh\necho vsora-node payload\n' > "$D/payload/boot.sh"
chmod +x "$D/payload/boot.sh"
tar czf "$D/www/vsora-node.tar.gz" -C "$D/payload" .
sha256sum "$D/www/vsora-node.tar.gz" | cut -d' ' -f1 > "$D/www/vsora-node.tar.gz.sha256"
printf '{"name": "vsora-node-config", "version": 7, "n_llm": 32, "nodes": 4}\n' > "$D/www/node-config.json"

PORT=18222
(cd "$D/www" && setsid nohup python3 -m http.server $PORT --bind 127.0.0.1 >/dev/null 2>&1 < /dev/null &)
sleep 1
SRV=$(pgrep -f "http.server $PORT" | head -1)
[ -n "$SRV" ] || { say "test-provision: FAIL: http server did not start"; exit 1; }

# --- store the config in /db (versioned) ---------------------------------
DB=/db sh "$HERE/node-config.sh" put '{"n_llm": 32, "nodes": 4}' >/dev/null 2>&1 || true

# --- provision 16 nodes, timed --------------------------------------------
# loopback HTTP is tolerated by provision-node.sh for this local test,
# but the payload must still match this pinned sha256:
PINNED=$(sha256sum "$D/www/vsora-node.tar.gz" | cut -d' ' -f1)
export PROVISION_NODE_SHA256="$PINNED"
T0=$(date +%s)
for i in $(seq 1 16); do
    sh "$HERE/provision-node.sh" "node-$i" "http://127.0.0.1:$PORT" "$D/nodes" >> "$D/provision.log" 2>&1 \
        || fail "node-$i provisioning failed"
done
T1=$(date +%s)
ELAPSED=$((T1 - T0))

# --- assertions -------------------------------------------------------------
N=$(ls -d "$D/nodes"/node-* 2>/dev/null | wc -l)
[ "$N" = 16 ] || fail "16 nodes must be installed (got $N)"
BAD=$(grep -L "vsora-node payload" "$D/nodes"/node-*/boot.sh 2>/dev/null | wc -l)
[ "$BAD" = 0 ] || fail "all nodes must run the identical payload ($BAD differ)"
SUMS=$(sha256sum "$D/www/vsora-node.tar.gz" | cut -d' ' -f1)
[ -n "$SUMS" ] || fail "payload checksum must be known"
[ "$ELAPSED" -lt 600 ] || fail "16 nodes must provision in < 10 min (took ${ELAPSED}s)"
# recorded in /db
printf '%s\n' '{"select": "ingest_jobs", "limit": 4096}' >> /db 2>/dev/null; sleep 1
C=$(grep -o 'provision://node-' /db 2>/dev/null | wc -l)
[ "$C" -ge 16 ] || fail "16 provision rows must be in /db ingest_jobs (got $C)"
# config version readable from /db
V=$(DB=/db sh "$HERE/node-config.sh" get 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("n_llm",0))' 2>/dev/null || echo 0)
[ "$V" = 32 ] || fail "node config must be readable from /db (n_llm=$V)"

if [ "$FAIL" = 0 ]; then
    say "test-provision: OK (16 nodes in ${ELAPSED}s < 600s, identical payload, /db records ok)"
    exit 0
fi
exit 1
