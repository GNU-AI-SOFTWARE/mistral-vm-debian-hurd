#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-gnumach-riscv64.sh — compile gnumach (port riscv64) NATIVEMENT
# dans la VM Debian 13 riscv64 : mig d'abord, puis le noyau.

set -u
R=/tmp/gnumach-build.txt
: > "$R"
log() { echo "$@" | tee -a "$R"; }

log "=== uname: $(uname -m) $(uname -r)"
sudo mkdir -p /mnt/data 2>/dev/null
sudo mount /dev/vdb /mnt/data 2>/dev/null || true

# --- dépendances de build -------------------------------------------------
missing=""
for t in gcc make autoreconf automake aclocal bison flex; do
    command -v $t >/dev/null 2>&1 || missing="$missing $t"
done
if [ -n "$missing" ]; then
    log "--- apt-get install:$missing"
    sudo apt-get update -qq >>"$R" 2>&1
    sudo apt-get install -y -qq build-essential autoconf automake libtool \
        texinfo bison flex gawk >>"$R" 2>&1
fi
log "gcc: $(gcc --version | head -1) / $(gcc -dumpmachine)"

# --- sources ---------------------------------------------------------------
rm -rf /tmp/gnumach-src && mkdir -p /tmp/gnumach-src
tar xf /mnt/data/gnumach-src.tar.gz -C /tmp/gnumach-src || { log "ERREUR extraction"; echo "GNUMACH-RISCV64-FAIL"; exit 1; }
# liens arch créés d'habitude par configure (AC_CONFIG_LINKS mach/machine) :
# mig en a besoin AVANT que gnumach soit configuré (bootstrap mig<-gnumach)
ln -sf ../../riscv64/include/mach/riscv64 /tmp/gnumach-src/gnumach-riscv64/include/mach/machine
ln -sf riscv64 /tmp/gnumach-src/gnumach-riscv64/machine

# --- 1. mig (natif riscv64) -------------------------------------------------
log "--- build mig"
S=$(date +%s)
(cd /tmp/gnumach-src/mig && autoreconf -fi >>"$R" 2>&1 && \
 ./configure TARGET_CPPFLAGS="-I/tmp/gnumach-src/gnumach-riscv64/include" >>"$R" 2>&1 && \
 make -j"$(nproc)" >>"$R" 2>&1)
rc=$?
E=$(date +%s)
log "MIG build rc=$rc en $((E-S))s"
chmod +x /tmp/gnumach-src/mig/mig 2>/dev/null
if [ $rc = 0 ] && [ -x /tmp/gnumach-src/mig/mig ]; then
    :
else
    log "MIG-FAIL — tail du log:"
    tail -25 "$R" | tee -a "$R"
    sudo cp "$R" /mnt/data/gnumach-build.txt 2>/dev/null || true
    echo "GNUMACH-RISCV64-FAIL"; exit 1
fi
log "mig: $(/tmp/gnumach-src/mig/mig -version 2>&1 | head -1)"
export MIGDIR=/tmp/gnumach-src/mig
export PATH="/tmp/gnumach-src/mig:$PATH"

# --- 2. gnumach riscv64 -----------------------------------------------------
log "--- build gnumach (riscv64 natif)"
S=$(date +%s)
(cd /tmp/gnumach-src/gnumach-riscv64 && autoreconf -fi >>"$R" 2>&1 && \
 ./configure MIG=/tmp/gnumach-src/mig/mig >>"$R" 2>&1 && \
 make -j"$(nproc)" >>"$R" 2>&1)
rc=$?
E=$(date +%s)
log "GNUMACH build rc=$rc en $((E-S))s"
if [ $rc = 0 ] && [ -f /tmp/gnumach-src/gnumach-riscv64/gnumach ]; then
    log "=== noyau: $(file -b /tmp/gnumach-src/gnumach-riscv64/gnumach | cut -c1-80)"
    log "=== taille: $(stat -c %s /tmp/gnumach-src/gnumach-riscv64/gnumach) octets"
    cp /tmp/gnumach-src/gnumach-riscv64/gnumach /mnt/data/gnumach-riscv64 2>/dev/null || sudo cp /tmp/gnumach-src/gnumach-riscv64/gnumach /mnt/data/gnumach-riscv64
    log "=== GNUMACH-RISCV64-OK"
else
    log "=== GNUMACH-RISCV64-FAIL (voir $R)"
    tail -20 "$R"
fi
sudo cp "$R" /mnt/data/gnumach-build.txt 2>/dev/null || true
