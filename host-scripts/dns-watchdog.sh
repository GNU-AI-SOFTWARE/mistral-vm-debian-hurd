#!/bin/sh
# DNS watchdog — auto-detect gateway and fix resolv.conf if DNS fails
LOG=/var/log/dns-watchdog.log
if ! getent hosts api.mistral.ai > /dev/null 2>&1; then
    GW=$(ip route | awk '/default/ {print $3; exit}')
    echo "$(date -Is) DNS FAIL (gw=$GW) — fixing resolv.conf" >> "$LOG"
    sudo chattr -i /etc/resolv.conf 2>/dev/null
    { [ -n "$GW" ] && echo "nameserver $GW"; echo "nameserver 8.8.8.8"; echo "nameserver 1.1.1.1"; } | sudo tee /etc/resolv.conf > /dev/null
    sudo chattr +i /etc/resolv.conf 2>/dev/null
fi
