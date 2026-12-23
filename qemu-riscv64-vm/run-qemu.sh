#!/bin/sh
# Lance la VM riscv64 Debian + disque de données (source Hurd) + seed cloud-init.
# Connexion console: claire / hurd
exec qemu-system-riscv64 \
  -machine virt -cpu rv64 -smp 4 -m 2G \
  -bios default \
  -kernel vmlinuz -initrd initrd.img \
  -append "root=/dev/vda1 rw console=ttyS0 ${1:-}" \
  -drive file=debian-riscv64.qcow2,if=virtio,format=qcow2 \
  -drive file=data.img,if=virtio,format=raw \
  -drive file=seed.img,if=virtio,format=raw,readonly=on \
  -nographic -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -device virtio-keyboard-pci -device virtio-tablet-pci
