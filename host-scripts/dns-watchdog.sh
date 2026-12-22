#!/bin/sh
LOG=/var/log/dns-watchdog.log
if ! getent hosts api.mistral.ai > /dev/null 2>&1; then
    echo "$(date -Is) DNS FAIL — fixing resolv.conf" >> "$LOG"
    sudo chattr -i /etc/resolv.conf 2>/dev/null
    printf 'nameserver 192.168.1.1\nnameserver 8.8.8.8\nnameserver 1.1.1.1\n' | sudo tee /etc/resolv.conf > /dev/null
    sudo chattr +i /etc/resolv.conf 2>/dev/null
fi
