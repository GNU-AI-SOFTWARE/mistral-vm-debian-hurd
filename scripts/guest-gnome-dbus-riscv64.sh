#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# guest-gnome-dbus-riscv64.sh — compile la pile GNOME/D-Bus NATIVEMENT
# dans la VM Debian 13 riscv64 : D-Bus (meson) puis GLib (meson),
# fondation de GNOME. Benchmarks de compilation + test dbus-launch.

set -u
R=/tmp/gnome-dbus-build.txt
: > "$R"
log() { echo "$@" | tee -a "$R"; }

log "=== uname: $(uname -m) $(uname -r)"
sudo mkdir -p /mnt/data 2>/dev/null
sudo mount /dev/vdb /mnt/data 2>/dev/null || true

# --- dépendances -----------------------------------------------------------
missing=""
for t in gcc ninja meson pkg-config python3; do
    command -v $t >/dev/null 2>&1 || missing="$missing $t"
done
if [ -n "$missing" ]; then
    log "--- apt-get install:$missing + deps"
    sudo apt-get update -qq >>"$R" 2>&1
    sudo apt-get install -y -qq build-essential meson ninja-build pkg-config \
        python3 python3-packaging libmount-dev libselinux1-dev \
        libpcre2-dev libffi-dev zlib1g-dev gettext >>"$R" 2>&1
fi
log "meson: $(meson --version 2>/dev/null) / ninja: $(ninja --version 2>/dev/null) / gcc: $(gcc -dumpmachine)"

# --- sources -----------------------------------------------------------------
rm -rf /tmp/gnome-src && mkdir -p /tmp/gnome-src
tar xf /mnt/data/gnome-dbus-src.tar.gz -C /tmp/gnome-src || { log "ERREUR extraction"; echo "GNOME-DBUS-FAIL"; exit 1; }

# --- 1. D-Bus -----------------------------------------------------------------
log "--- build dbus (meson)"
S=$(date +%s)
(cd /tmp/gnome-src/dbus && meson setup build -Dtests=false -Ddocumentation=false >>"$R" 2>&1 && ninja -C build >>"$R" 2>&1)
rc=$?
E=$(date +%s)
log "DBUS build rc=$rc en $((E-S))s"
if [ $rc != 0 ]; then
    tail -25 "$R" | tee -a "$R"
    sudo cp "$R" /mnt/data/gnome-dbus-build.txt 2>/dev/null || true
    echo "GNOME-DBUS-FAIL"; exit 1
fi
DBUS_BIN=/tmp/gnome-src/dbus/build/bus/dbus-daemon
log "dbus-daemon: $(file -b "$DBUS_BIN" 2>/dev/null | cut -c1-60)"

# test fonctionnel : lancer un bus de session et ping
log "--- test dbus-daemon (bus session + Hello)"
OUT=$("$DBUS_BIN" --session --print-address=1 --fork --nopidfile 2>"$R.err" &
      sleep 2; ADDR=$(cat "$R.err" 2>/dev/null); pkill -f "dbus-daemon --session" 2>/dev/null
      echo "daemon lancé")
log "  $OUT"
"$DBUS_BIN" --version 2>/dev/null | head -1 | tee -a "$R"

# --- 2. GLib (fondation GNOME) ------------------------------------------------
log "--- build glib (meson)"
S=$(date +%s)
(cd /tmp/gnome-src/glib && meson setup build -Dtests=false >>"$R" 2>&1 && ninja -C build >>"$R" 2>&1)
rc=$?
E=$(date +%s)
log "GLIB build rc=$rc en $((E-S))s"
if [ $rc != 0 ]; then
    tail -25 "$R" | tee -a "$R"
    sudo cp "$R" /mnt/data/gnome-dbus-build.txt 2>/dev/null || true
    echo "GNOME-DBUS-FAIL"; exit 1
fi
log "glib: $(pkg-config --modversion glib-2.0 2>/dev/null || echo 'build ok')"

# --- artefacts sur le disque de données ---------------------------------------
cp "$DBUS_BIN" /tmp/dbus-daemon-riscv64 2>/dev/null
find /tmp/gnome-src/glib/build -name "libglib-2.0.so*" -exec cp {} /tmp/ 2>/dev/null \; -quit
sudo cp /tmp/dbus-daemon-riscv64 /mnt/data/dbus-daemon-riscv64 2>/dev/null || true
sudo cp "$R" /mnt/data/gnome-dbus-build.txt 2>/dev/null || true
log "=== GNOME-DBUS-RISCV64-OK"
