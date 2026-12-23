#!/bin/sh
# Lance la VM riscv64 avec sortie graphique VNC (1024x800) sur localhost:5900.
# Usage:
#   ./run-gnome.sh              -> QEMU au premier plan
#   ./run-gnome.sh fullscreen   -> QEMU en arrière-plan + vncviewer plein écran
set -e
cd "$(dirname "$0")"

start_qemu() {
  exec qemu-system-riscv64 \
    -machine virt -cpu rv64 -smp 4 -m 4G \
    -bios default \
    -kernel vmlinuz -initrd initrd.img \
    -append "root=/dev/vda1 rw console=ttyS0 video=1024x800" \
    -drive file=debian-riscv64.qcow2,if=virtio,format=qcow2 \
    -drive file=data.img,if=virtio,format=raw \
    -drive file=seed.img,if=virtio,format=raw,readonly=on \
    -netdev user,id=n0,hostfwd=tcp::2223-:22 -device virtio-net-pci,netdev=n0 \
    -device virtio-gpu-pci,xres=1024,yres=800 \
    -device virtio-keyboard-pci -device virtio-tablet-pci \
    -display vnc=:0
}

if [ "${1:-}" = "fullscreen" ]; then
  command -v vncviewer >/dev/null || { echo "installe tigervnc-viewer: sudo apt-get install -y tigervnc-viewer" >&2; exit 1; }
  start_qemu > qemu-vnc.log 2>&1 &
  echo $! > qemu.pid
  echo "QEMU lancé (pid $(cat qemu.pid)), VNC sur localhost:5900..."
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    if ss -tln 2>/dev/null | grep -q ':5900 '; then break; fi
  done
  exec vncviewer -FullScreen localhost:5900
else
  start_qemu
fi
