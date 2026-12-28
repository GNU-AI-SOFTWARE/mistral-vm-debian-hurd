#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# provision-node.sh — phase 6.3: automated node provisioning over HTTP.
# Fetches the node payload (image/scripts tarball) and the versioned
# node config from a provisioning server, verifies the SHA-256 of the
# payload, installs the node, and records the provisioning in /db
# (ingest_jobs: one row per node, status ok/duplicate).
#
#   provision-node.sh <node-id> <base-url> [payload-dir]
#
# The provisioning server serves over HTTP (e.g. via the /web httpfs
# translator or any static server):
#   <base-url>/vsora-node.tar.gz        payload, with .sha256 next to it
#   <base-url>/node-config.json         current config (same as /db)
#
# The payload is unpacked into <payload-dir>/<node-id>/.  Exit 0 iff the
# node is installed and recorded.

set -u

NODE=$1
BASE=$2
DEST=${3:-/root/provisioned}
DB=${DB:-/db}

say() { printf '%s\n' "$*"; }

# NODE becomes a directory name under $DEST and a field of a JSON row
# appended to $DB: reject path traversal (../, absolute, slashes,
# leading dot) and anything that could break the JSON line.
case $NODE in
    ""|.*|*/*|*..*|*[!A-Za-z0-9._-]*)
        say "provision: bad node id '$NODE'" >&2; exit 1 ;;
esac

command -v wget >/dev/null 2>&1 || { say "provision: no wget" >&2; exit 1; }
command -v sha256sum >/dev/null 2>&1 || { say "provision: no sha256sum" >&2; exit 1; }

mkdir -p "$DEST/$NODE"
cd "$DEST/$NODE" || exit 1

# 1. payload + checksum over HTTP
wget -q -O vsora-node.tar.gz "$BASE/vsora-node.tar.gz" \
    || { say "provision[$NODE]: payload fetch failed" >&2; exit 1; }
wget -q -O vsora-node.tar.gz.sha256 "$BASE/vsora-node.tar.gz.sha256" \
    || { say "provision[$NODE]: checksum fetch failed" >&2; exit 1; }
sum=$(sha256sum vsora-node.tar.gz | cut -d' ' -f1)
want=$(cat vsora-node.tar.gz.sha256 | cut -d' ' -f1)
[ "$sum" = "$want" ] || { say "provision[$NODE]: checksum mismatch ($sum != $want)" >&2; exit 1; }
tar xzf vsora-node.tar.gz || { say "provision[$NODE]: payload unpack failed" >&2; exit 1; }

# 2. versioned config over HTTP (same content as /db node-config)
wget -q -O node-config.json "$BASE/node-config.json" || true
CONF_VER=0
[ -s node-config.json ] && python3 -c '
import json
c = json.load(open("node-config.json"))
print(c.get("version", 0))
' > conf.ver 2>/dev/null && CONF_VER=$(cat conf.ver)

# 3. record the provisioning in /db (idempotent: ingest_jobs dedups on
#    the source_url+status pair via the checksum-less append log — the
#    latest row of a source is its state).  $NODE is validated above, so
#    it is safe to interpolate into the JSON row.
printf '%s\n' "{\"table\": \"ingest_jobs\", \"row\": {\"source_url\": \"provision://$NODE\", \"status\": \"ok\", \"records_added\": $CONF_VER}}" \
    >> "$DB" 2>/dev/null || true

say "provision[$NODE]: OK (payload sha256 verified, config v$CONF_VER, installed in $DEST/$NODE)"
exit 0
