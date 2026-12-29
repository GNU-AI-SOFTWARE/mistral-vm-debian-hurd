#!/bin/sh
# guest-node-boot.sh — vsora-node boot hook (phase 6.1): bring the whole
# GNU AI fleet up, then self-check and report.  Idempotent.
set -u
export BOOT_START=${BOOT_START:-$(date +%s)}
sh /root/scripts/guest-boot-translators.sh
rc=$?
sh /root/scripts/guest-boot-check.sh || rc=1
exit $rc
