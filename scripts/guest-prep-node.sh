#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-prep-node.sh — phase 6.1: one-time preparation of a vsora-node
# guest from the pristine Debian GNU/Hurd CI image.  Everything the
# fresh image lacks and the GNU AI fleet needs:
#   - build deps: autotools, pkg-config, libpq-dev, libcurl4-openssl-dev,
#     gnumach-dev + restore the multiarch mach headers into
#     /usr/include/mach (guest-restore-mach-headers.sh does it, the cp
#     fallback below covers it when the script is absent)
#   - PostgreSQL 19 + roles root/gnuai + database gnuai + local trust
#     auth (Hurd peer auth is broken for su, phase 6.1 finding)
#   - /root/scripts (boot fleet + boot-check) and /root/src binaries
#
# Run once inside the guest (or via hurd_vm.py <img> guest-prep-node.sh):
#   sh /root/scripts/guest-prep-node.sh

set -u
export DEBIAN_FRONTEND=noninteractive

say() { printf '%s\n' "$*"; }

say "== packages"
apt-get update -q >/dev/null 2>&1 || true
apt-get install -y -q postgresql libpq-dev libcurl4-openssl-dev pkg-config \
    gnumach-dev autotools-dev gcc make 2>&1 | tail -1 || true
# ssl-cert's postinst breaks on this image (groupadd with empty GID):
groupadd ssl-cert 2>/dev/null || true
dpkg --configure -a >/dev/null 2>&1 || true

say "== mach headers"
cp -n /usr/include/x86_64-gnu/mach/*.h /usr/include/mach/ 2>/dev/null || true
[ -f /root/guest-restore-mach-headers.sh ] \
    && sh /root/guest-restore-mach-headers.sh >/dev/null 2>&1 || true

say "== postgresql roles + database"
pg_ctlcluster 19 main start 2>/dev/null || service postgresql start 2>/dev/null || true
# pg_hba: scram-sha-256 on every TCP (host) line — in particular on
# 127.0.0.1, where the role passwords below are used; trust ONLY on
# the local socket (Hurd peer auth is broken for su, phase 6.1).
HBA=/etc/postgresql/19/main/pg_hba.conf
if [ -f "$HBA" ]; then
    sed -i -e '/^host[[:space:]]/ s/\(scram-sha-256\|md5\|trust\|ident\|peer\)[[:space:]]*$/scram-sha-256/' \
           -e '/^local[[:space:]]/ s/\(scram-sha-256\|md5\|trust\|ident\|peer\)[[:space:]]*$/trust/' \
           "$HBA" 2>/dev/null || true
fi
pg_ctlcluster 19 main reload 2>/dev/null || true
# Role passwords: from the env when provided, else a strong random one
# stored in a 0600 file (never hardcoded, never on a command line).
PASS_FILE=${GNUAI_DB_PASS_FILE:-/root/.gnuai-db-pass}
if [ -n "${GNUAI_DB_PASS:-}" ]; then
    DB_PASS=$GNUAI_DB_PASS
elif [ -f "$PASS_FILE" ]; then
    DB_PASS=$(cat "$PASS_FILE")
else
    umask 077
    DB_PASS=$(openssl rand -hex 24 2>/dev/null || head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
    printf '%s\n' "$DB_PASS" > "$PASS_FILE"
    chmod 600 "$PASS_FILE"
fi
# single quotes in the password would break the SQL literal: double them
DB_PASS_SQL=$(printf '%s' "$DB_PASS" | sed "s/'/''/g")
# password via stdin, never on the psql command line (visible in ps)
printf "CREATE ROLE root LOGIN SUPERUSER PASSWORD '%s';\n" "$DB_PASS_SQL" \
    | psql -U postgres 2>/dev/null \
    || printf "ALTER ROLE root WITH PASSWORD '%s';\n" "$DB_PASS_SQL" \
       | psql -U postgres 2>/dev/null || true
printf "CREATE ROLE gnuai LOGIN SUPERUSER PASSWORD '%s';\n" "$DB_PASS_SQL" \
    | psql -U postgres 2>/dev/null \
    || printf "ALTER ROLE gnuai WITH PASSWORD '%s';\n" "$DB_PASS_SQL" \
       | psql -U postgres 2>/dev/null || true
psql -U postgres -c "CREATE DATABASE gnuai OWNER gnuai;" 2>/dev/null || true

say "== done: node image ready (boot the fleet with /root/scripts/guest-boot-translators.sh)"
