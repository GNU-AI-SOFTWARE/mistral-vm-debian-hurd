# gnumach riscv64 — compilation native dans la VM QEMU riscv64

Date : 2026-12-26. Source : `github.com/hakanrw/gnumach-riscv64` (port WIP)
+ `git.savannah.gnu.org/git/hurd/mig.git`. VM : Debian 13 riscv64,
QEMU `virt`/rv64 TCG, 4 vCPU, 4 Gio, gcc 14.2.0 (`riscv64-linux-gnu`).

## Résultat

- `mig` : build natif riscv64, rc=0 en **414 s**
- `gnumach` : build natif riscv64, rc=0 en **1425 s** (make -j4)
- Noyau : `gnumach` = image brute `objcopy -O binary` de `gnumach.elf`,
  **376 624 octets**, lien `riscv64/ldscript`, `KERNEL_MAP_BASE=0xffffffff80000000`.
  Chargeable par OpenSBI/QEMU via `-kernel gnumach` (entrée `_start` à
  `0x80200000`, console UART NS16550 polled).

## Pièges de bootstrap (résolus dans scripts/guest-gnumach-riscv64.sh)

1. autotools absents de l'image de base → apt install build-essential
   autoconf automake bison flex.
2. mig a besoin des en-têtes gnumach AVANT que gnumach soit configuré :
   créer les liens arch manuellement
   `include/mach/machine -> ../../riscv64/include/mach/riscv64` et
   `machine -> riscv64` (faits d'habitude par `AC_CONFIG_LINKS`).
3. le wrapper `mig` n'est pas exécutable après le build → `chmod +x`,
   et il localise `migcom` via `MIGDIR` → `export MIGDIR=.../mig`.

## Lancement

    RISCV64_DATA_IMG=/home/claire/tmp/riscv64-data2.img \
      python3 riscv64_vm.py scripts/guest-gnumach-riscv64.sh --ram 4G --smp 4

Le noyau compilé est copié sur le disque de données (`/gnumach-riscv64`),
récupérable hors VM via debugfs.
