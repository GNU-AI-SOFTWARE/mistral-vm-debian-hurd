# VM Debian 13 riscv64 avec GNOME — QEMU

## Lancement

```bash
# Avec affichage VNC (GNOME) sur localhost:5900
./run-gnome.sh

# Avec console série
./run-qemu.sh
```

## Connexion

- **VNC** : `vncviewer localhost:5900` — login `claire` / mot de passe `hurd`
- **SSH** : `ssh -i ~/.ssh/id_ed25519_claireivanenka -p 2223 claire@127.0.0.1`

## Images requises (dans ce répertoire)

- `vmlinuz`, `initrd.img` — kernel + initrd Debian riscv64
- `debian-riscv64.qcow2` — disque système (16G, GNOME installé)
- `data.img` — disque de données (512M)
- `seed.img` — cloud-init CIDATA (user: claire, password: hurd, sudo NOPASSWD)

## Spécifications VM

- Machine: `virt`, CPU `rv64`, 4 vCPU, 4G RAM
- GPU: `virtio-gpu-pci` 1024x800
- Réseau: user-mode NAT, SSH forward port 2223 → 22
- Affichage: VNC sur `:0` (port 5900)
