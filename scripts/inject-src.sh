#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# Inject a file into /root/ of the prepared CI image without booting
# the VM: extract the root partition with dd, write the file with
# debugfs, put the partition back.  Used to feed pre-built source
# tarballs to guest scripts when the guest network is unusable.
#
#   ./inject-src.sh <file-to-inject>
#   ./inject-src.sh <source-image> <file-to-inject>   (image arg optional)
#   e.g. ./inject-src.sh ~/inference-src.tar.gz
#
# Requires: no VM running on the image, e2fsprogs (e2fsck/debugfs are
# looked up in /usr/sbin and /sbin too, via hurd_vm.find_tool), python3
# (uses hurd_vm.root_partition).  The CI image is modified in place;
# pass --fresh to hurd_vm.py afterwards to rebuild it from scratch.
#
# The extracted root partition (~1 GB) goes to ${TMPDIR:-/tmp}: on
# hosts where /tmp is a small tmpfs, set TMPDIR to a big disk, e.g.
#   TMPDIR=$HOME/tmp ./inject-src.sh ~/inference-src.tar.gz

set -eu

case $# in
    1) file=$1 ;;
    2) file=$2 ;;   # first arg (source image) is informational only
    *) echo "usage: inject-src.sh [source-image] <file>" >&2; exit 2 ;;
esac
here=$(cd "$(dirname "$0")" && pwd)
# Same default as hurd_vm.py (CI_IMAGE), overridable the same way;
# the CI copy is always named debian-hurd-ci.img next to hurd_vm.py:
ci=${HURD_VM_CI_IMAGE:-$here/debian-hurd-ci.img}
[ -f "$ci" ] || { echo "no CI image: $ci (run hurd_vm.py once first)" >&2; exit 1; }
# validate the image path before splicing it into python -c below
# (same charset as hurd_vm.validate_ci_image_path): a value with a
# quote would break out of the Python string literal
case "$ci" in
    ''|*[!A-Za-z0-9._/@+=-]*) echo "inject-src.sh: bad image path: $ci" >&2; exit 1 ;;
esac
[ -f "$file" ] || { echo "no such file: $file" >&2; exit 1; }

# The image is modified IN PLACE below: take an exclusive lock so two
# inject/build runs cannot interleave their dd/e2fsck/debugfs steps,
# and refuse to touch an image a VM is currently running on.
# One canonical lockfile shared by every in-place mutator of the image
# (hurd_vm.py uses "<img>.lock" too): distinct lock names let dd
# write-backs interleave and tear the image.
lock="$ci.lock"
exec 9>"$lock" || { echo "inject-src.sh: cannot open lock $lock" >&2; exit 1; }
flock -n 9 || { echo "inject-src.sh: another inject/build holds $lock" >&2; exit 1; }
running=$(python3 -c "
import sys
sys.path.insert(0, '$(cd "$here/.." && pwd)')
import hurd_vm as h
pids = h.find_running_vms('$ci')
print(' '.join(str(p) for p in pids))
" 2>/dev/null)
[ -z "$running" ] || { echo "inject-src.sh: a VM is running on $ci (pid $running); stop it first" >&2; exit 1; }

# The file name and its resolved path are interpolated into debugfs
# -R command strings below (space-separated, quote-parsed by debugfs):
# reject anything outside a safe charset so a hostile name cannot
# inject extra debugfs commands (or break the write).
src=$(readlink -f "$file")
base=$(basename "$file")
case $src$base in
    *[!A-Za-z0-9._/+@=-]*) echo "inject-src.sh: unsafe file name: $file" >&2; exit 1 ;;
esac

read -r lba sectors e2fsck debugfs <<PYEOF
$(cd "$here" && python3 -c "
import sys
sys.path.insert(0, '$(cd "$here/.." && pwd)')   # hurd_vm.py lives at the repo root
import hurd_vm as h
print(*h.root_partition('$ci'), h.find_tool('e2fsck'), h.find_tool('debugfs'))
")
PYEOF

# lba/sectors are dd skip=/count= arguments below: they must be plain
# positive integers, and the partition must lie inside the image —
# otherwise dd would read/write out of bounds (or truncate the image).
case $lba in ''|*[!0-9]*) echo "inject-src.sh: bad lba '$lba'" >&2; exit 1 ;; esac
case $sectors in ''|*[!0-9]*) echo "inject-src.sh: bad sectors '$sectors'" >&2; exit 1 ;; esac
[ "$lba" -gt 0 ] && [ "$sectors" -gt 0 ] || { echo "inject-src.sh: lba/sectors must be > 0" >&2; exit 1; }
img_sectors=$(( $(stat -c %s "$ci") / 512 ))
[ $(( lba + sectors )) -le "$img_sectors" ] || {
    echo "inject-src.sh: partition [$lba, $((lba+sectors))) exceeds image size ($img_sectors sectors)" >&2; exit 1; }

part=$(mktemp "${TMPDIR:-/tmp}/hurd-rootpart.XXXXXX")
trap 'rm -f "$part"' EXIT
dd if="$ci" of="$part" bs=512 skip="$lba" count="$sectors" status=none
# e2fsck exit codes: 0 = clean, 1-3 = errors corrected, >=4 = unfixable.
# Under set -e a corrected filesystem (rc=1) must NOT abort the script:
set +e
"$e2fsck" -fy "$part" >/dev/null 2>&1
frc=$?
set -e
[ "$frc" -lt 4 ] || { echo "e2fsck failed (rc=$frc) on the extracted partition" >&2; exit 1; }
# rm first: debugfs "write" refuses to overwrite an existing file
"$debugfs" -w -R "rm /root/$base" "$part" >/dev/null 2>&1 || true
"$debugfs" -w -R "write $src /root/$base" "$part"
dd if="$part" of="$ci" bs=512 seek="$lba" conv=notrunc status=none
echo "injected $file into $ci as /root/$base"
