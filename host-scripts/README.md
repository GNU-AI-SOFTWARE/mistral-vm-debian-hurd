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

## dmesg analysis (2026-12-22 16:30) — WiFi AX201 deauth loops = freeze cause

dmesg showed: 3x `wlp0s20f3: deauthenticating ... by local choice` → WiFi drops → DNS dies → Vibe freezes.
No OOM, no lockups, no NVMe errors, KVM works fine.

Fixes:
- `/etc/modprobe.d/iwlwifi-freeze-fix.conf`: power_save=0, bt_coex_active=0
- `/etc/NetworkManager/conf.d/wifi-freeze-fix.conf`: wifi.powersave=2 (disabled)
- `/etc/sysctl.d/99-wifi-freeze-fix.conf`: use_tempaddr=0, swappiness=10
- `/etc/tmpfiles.d/gnu-ai-freeze-fix.conf`: USB autosuspend off, PCIe ASPM=performance
- GRUB cmdline: usbcore.autosuspend=-1 pcie_aspm=off intel_idle.max_cstate=1
- BIND9 local resolver on 127.0.0.1 (already done)

## Kernel freeze root cause (2026-12-22 21:35) — FOUND IN JOURNAL

705× `kernel: BUG: Bad rss-counter state mm:... type:MM_ANONPAGES val:1` starting 17:30,
exactly when the 4 reboots happened (boots -4..-1 all ended with these BUGs).
Kernel 6.12.122+deb13-amd64 + THP=always = known trigger.

Also: `pstore: backend (efi_pstore) writing error (-28)` = EFI pstore full (ENOSPC).

Fixes applied:
- THP: `always` → `madvise`, defrag → `never` (runtime + /etc/tmpfiles.d/thp.conf persistent)
- `vm.nr_hugepages=0` in /etc/sysctl.d/99-freeze-fix.conf
- pstore cleaned
- WiFi AX201 deauth fixes from earlier (iwlwifi opts, NM powersave off)
- BIND9 local DNS on 127.0.0.1

## Persistent freeze fix (2026-12-22 21:40)

- `transparent_hugepage=madvise` in GRUB cmdline (survives reboot even if tmpfiles fails)
- systemd service `gnuai-kernel-tuning.service` (enabled): applies THP=madvise, ASPM=performance, USB autosuspend=on at every boot as root
- This replaces the tmpfiles.d approach which failed with "Operation not permitted"
