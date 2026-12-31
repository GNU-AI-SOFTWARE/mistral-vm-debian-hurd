#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Claire Marie Coralie Énée <claire@gnu-ai.org>
#
# build-node-image.sh — phase 6.1: assemble a vsora-node image from the
# prepared CI image.  The node image is the CI image plus:
#   - /root/scripts/guest-node-boot.sh  (boot hook: starts postgres,
#     mounts /db /llm1..N /orchestrate /api /web, then runs the
#     guest-boot-check.sh self-check and writes /root/boot-report.json)
#   - the translator sources/binaries under /root/src and /root/GNU-AI
#     (injected as a tarball when present)
#
#   build-node-image.sh [output.img] [payload.tar.gz]
#
# The output boots with:  python3 hurd_vm.py vsora-node.img /root/scripts/guest-node-boot.sh
# (or the image's own boot runs the hook when installed in rc.local).
#
# Requires: the CI image (debian-hurd-ci.img next to hurd_vm.py),
# e2fsprogs, python3, and NO VM running on the images.

set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT=${1:-$here/vsora-node.img}
PAYLOAD=${2:-}

ci=${HURD_VM_CI_IMAGE:-$here/debian-hurd-ci.img}
# validate the image path before splicing it into python -c below
case "$ci" in
    ''|*[!A-Za-z0-9._/@+=-]*) echo "build-node-image: bad image path: $ci" >&2; exit 1 ;;
esac
[ -f "$ci" ] || { echo "build-node-image: no CI image: $ci" >&2; exit 1; }

# Exclusive lock so two builds cannot interleave, and refuse to read
# an image a VM is currently running on (the copy below bypasses
# QEMU's lock on purpose — it must not race a live VM).
# canonical lockfile shared with hurd_vm.py and inject-src.sh
lock="$ci.lock"
exec 9>"$lock" || { echo "build-node-image: cannot open lock $lock" >&2; exit 1; }
flock -n 9 || { echo "build-node-image: another build/inject holds $lock" >&2; exit 1; }
running=$(python3 -c "
import sys
sys.path.insert(0, '$here/..')
import hurd_vm as h
print(' '.join(str(p) for p in h.find_running_vms('$ci') + h.find_running_vms('$OUT')))
" 2>/dev/null)
[ -z "$running" ] || { echo "build-node-image: a VM is running on $ci or $OUT (pid $running); stop it first" >&2; exit 1; }

# 1. fresh copy of the CI image
cp "$ci" "$OUT"
echo "build-node-image: copied $ci -> $OUT"

# 2. build the boot hook script into a payload tarball
hook="$here/guest-node-boot.sh"
cat > "$hook" <<'EOF'
#!/bin/sh
# guest-node-boot.sh — vsora-node boot hook (phase 6.1): bring the whole
# GNU AI fleet up, then self-check and report.  Idempotent.
set -u
export BOOT_START=${BOOT_START:-$(date +%s)}
sh /root/scripts/guest-boot-translators.sh
rc=$?
sh /root/scripts/guest-boot-check.sh || rc=1
exit $rc
EOF
chmod +x "$hook"

payload=$(mktemp "${TMPDIR:-/tmp}/node-payload.XXXXXX.tar.gz")
trap 'rm -f "$payload"' EXIT
tar -czf "$payload" -C "$here" \
    guest-node-boot.sh scripts/guest-boot-translators.sh scripts/guest-boot-check.sh
if [ -n "$PAYLOAD" ] && [ -f "$PAYLOAD" ]; then
    # A PAYLOAD starting with '-' would be parsed as tar options
    # (e.g. --checkpoint-action=...): reject it, and use `--` anyway.
    case $PAYLOAD in
        -*) echo "build-node-image: PAYLOAD must be a path, not an option: $PAYLOAD" >&2; exit 1 ;;
    esac
    tar -czf "$payload" -C / -- "$PAYLOAD" --append 2>/dev/null || true
fi

# 3. inject the payload into /root of the image (no VM needed)
"$here/inject-src.sh" "$OUT" "$payload"

echo "build-node-image: OK -> $OUT"
echo "boot it with: python3 $here/hurd_vm.py $OUT /root/scripts/guest-node-boot.sh"
