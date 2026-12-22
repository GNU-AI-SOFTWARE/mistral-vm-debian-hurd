# Host freeze fixes (2026-12-22)

Root cause: NetworkManager set `nameserver 127.0.0.1` only (local dnsmasq).
When dnsmasq's upstream failed, ALL DNS resolution died → Vibe app froze
with `ConnectError: Temporary failure in name resolution` (see vibe-rs.log).

Fixes:
1. /etc/resolv.conf → real DNS (192.168.1.1, 8.8.8.8, 1.1.1.1), chattr +i
2. NM connection: ipv4.dns + ignore-auto-dns=yes
3. dns-watchdog.sh cron every 2 min
4. Disk cleanup: journal vacuum, apt clean, removed CI image + raw datasets
