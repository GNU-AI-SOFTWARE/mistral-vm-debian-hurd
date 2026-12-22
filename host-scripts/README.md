# Host freeze fixes (2026-12-22)

Root cause: NetworkManager set `nameserver 127.0.0.1` only (local dnsmasq).
When dnsmasq's upstream failed, ALL DNS resolution died → Vibe app froze
with `ConnectError: Temporary failure in name resolution` (see vibe-rs.log).

Fixes:
1. /etc/resolv.conf → real DNS (192.168.1.1, 8.8.8.8, 1.1.1.1), chattr +i
2. NM connection: ipv4.dns + ignore-auto-dns=yes
3. dns-watchdog.sh cron every 2 min
4. Disk cleanup: journal vacuum, apt clean, removed CI image + raw datasets

## VM freeze fix (added 2026-12-22 16:15)

32 SSH/QEMU timeouts found in session logs — the Hurd VM's sshd wedges,
making every SSH command hang until timeout = looks like a host freeze.

Fixes:
- `~/.ssh/config`: `Host 127.0.0.1` → ConnectTimeout=5, ServerAliveCountMax=2
- `vm-watchdog.sh` cron every 5 min: if SSH fails 2x, kill+restart QEMU
- Correct DNS: gateway 10.195.36.98 (auto-detected) + 8.8.8.8 + 1.1.1.1
- Host PG: ANALYZE/VACUUM on 1.3M-row training_data + source_url index

## BIND9 as local resolver (2026-12-22 16:20)

User runs bind9 → configured as caching forwarder on 127.0.0.1:53:
- `/etc/bind/named.conf.options`: listen-on 127.0.0.1 + any, forwarders = gateway + 8.8.8.8 + 1.1.1.1, cache 512MB
- `/etc/NetworkManager/NetworkManager.conf`: `dns=none` (no more dnsmasq)
- `/etc/resolv.conf`: `nameserver 127.0.0.1` + `options timeout:1 attempts:2` (immutable)
- systemd override: `Restart=always RestartSec=3` for named.service
- dns-watchdog now checks BIND9 via `dig @127.0.0.1` and restarts if needed
