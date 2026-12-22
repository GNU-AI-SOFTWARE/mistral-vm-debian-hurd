#!/bin/sh
# dns-watchdog.sh — BIND9-based DNS watchdog for gnu-ai host.
# If local BIND9 (127.0.0.1) fails, restart it; if DNS totally fails, add fallback.
LOG=/var/log/dns-watchdog.log

# 1. Check if BIND9 answers on loopback
if ! dig @127.0.0.1 api.mistral.ai +short +time=2 +tries=1 > /dev/null 2>&1; then
    echo "$(date -Is) BIND9 not answering on 127.0.0.1 — restarting" >> "$LOG"
    sudo systemctl restart named 2>/dev/null
    sleep 2
fi

# 2. If still failing, check system DNS and fix resolv.conf
if ! getent hosts api.mistral.ai > /dev/null 2>&1; then
    GW=$(ip route | awk '/default/ {print $3; exit}')
    echo "$(date -Is) DNS FAIL (gw=$GW) — fixing resolv.conf to use BIND9" >> "$LOG"
    sudo chattr -i /etc/resolv.conf 2>/dev/null
    printf '# Local BIND9 caching resolver\nnameserver 127.0.0.1\noptions timeout:1 attempts:2 rotate\n' | sudo tee /etc/resolv.conf > /dev/null
    sudo chattr +i /etc/resolv.conf 2>/dev/null
    # If BIND9 is down, fall back to gateway directly
    if ! dig @127.0.0.1 +short +time=1 +tries=1 > /dev/null 2>&1; then
        echo "$(date -Is) BIND9 down — fallback to gateway $GW" >> "$LOG"
        sudo chattr -i /etc/resolv.conf 2>/dev/null
        { [ -n "$GW" ] && echo "nameserver $GW"; echo "nameserver 8.8.8.8"; echo "nameserver 1.1.1.1"; } | sudo tee /etc/resolv.conf > /dev/null
        sudo chattr +i /etc/resolv.conf 2>/dev/null
    fi
fi
