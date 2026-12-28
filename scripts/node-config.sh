#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# node-config.sh — phase 6.3: versioned node configuration in /db.
# The config of a vsora-node is stored as a row of the `models` table
# (frozen schema): name="vsora-node-config", version=N (monotonic),
# payload=JSON config.  The highest version is the current one.
#
#   node-config.sh get                 # print the current config (payload)
#   node-config.sh put '<json>'        # store a new version (max+1)
#   node-config.sh history [N]         # last N versions (id, version)
#
# Requires a mounted /db (node) or a /db reachable via --db-path.

set -u

DB=${DB:-/db}
NAME=vsora-node-config

say() { printf '%s\n' "$*"; }
db_ask() {  # db_ask '<line>' — append, wait, print the response line
    printf '%s\n' "$1" >> "$DB" 2>/dev/null || return 1
    sleep 0.5
    tail -1 "$DB" 2>/dev/null
}

case "${1:-}" in
get)
    # latest version: order id DESC limit 1, filtered by name client-side
    r=$(db_ask "{\"select\": \"models\", \"limit\": 4096, \"order\": \"id DESC\"}") || {
        say "node-config: /db unreachable" >&2; exit 1; }
    printf '%s' "$r" | python3 -c '
import json, sys
try:
    rows = json.loads(sys.stdin.read().strip().splitlines()[-1])["rows"]
except Exception:
    sys.exit(1)
for r in rows:
    if r.get("name") == "vsora-node-config":
        print(r["payload"]); sys.exit(0)
sys.exit(1)
' || { say "node-config: no config stored yet" >&2; exit 1; }
    ;;
put)
    [ $# -ge 2 ] || { say "usage: node-config.sh put '<json>'" >&2; exit 2; }
    payload=$2
    # /db is a line protocol: a newline/control char in the payload would
    # inject extra lines into the log.  Strip them before JSON-escaping.
    payload=$(printf '%s' "$payload" | tr -d '\000-\037\177')
    esc=$(printf '%s' "$payload" | sed 's/\\/\\\\/g; s/"/\\"/g')
    cur=$(db_ask "{\"select\": \"models\", \"limit\": 4096, \"order\": \"id DESC\"}") || cur=""
    ver=$(printf '%s' "$cur" | python3 -c '
import json, sys
try:
    rows = json.loads(sys.stdin.read().strip().splitlines()[-1])["rows"]
    vs = [r["version"] for r in rows if r.get("name") == "vsora-node-config"]
    print(max(vs) + 1 if vs else 1)
except Exception:
    print(1)
')
    r=$(db_ask "{\"table\": \"models\", \"row\": {\"name\": \"$NAME\", \"version\": $ver, \"payload\": \"$esc\"}}") || {
        say "node-config: /db unreachable" >&2; exit 1; }
    case "$r" in *'"ok"'*|*'"duplicate"'*) say "node-config: stored version $ver"; exit 0;; *) say "node-config: /db refused: $r" >&2; exit 1;; esac
    ;;
history)
    n=${2:-10}
    r=$(db_ask "{\"select\": \"models\", \"limit\": 4096, \"order\": \"id DESC\"}") || exit 1
    printf '%s' "$r" | python3 -c '
import json, sys
n = int(sys.argv[1])
try:
    rows = json.loads(sys.stdin.read().strip().splitlines()[-1])["rows"]
except Exception:
    sys.exit(1)
c = 0
for r in rows:
    if r.get("name") == "vsora-node-config":
        print(r["id"], r["version"], r["created_at"]); c += 1
        if c >= n: break
' "$n"
    ;;
*)
    say "usage: node-config.sh get|put '<json>'|history [N]" >&2
    exit 2
    ;;
esac
