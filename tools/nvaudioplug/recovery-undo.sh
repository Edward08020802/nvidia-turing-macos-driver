#!/bin/bash
# For the Recovery Terminal only, when macOS no longer starts with P15AudioPlug.kext: takes the kext out and puts back the kernel
# collection saved before it was installed. Works on the volume this file lies on. In macOS itself use: install.sh --undo
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd -P); V=$(printf '%s' "$D" | sed -nE 's#^(/Volumes/[^/]+|/private/tmp/[^/]+)/.*#\1#p'); V=${V:-/}
B=$(ls -d "$D"/build/nvaudioplug/backups/*/AuxiliaryKernelExtensions.kc 2>/dev/null | head -1)   # the oldest: from before the first install
KC=$V/Library/KernelCollections/AuxiliaryKernelExtensions.kc; K=$V/Library/Extensions/P15AudioPlug.kext
case "$V" in /Volumes/?*|/private/tmp/*) ;; *) echo "STOP: this is the running system ($V); use install.sh --undo"; exit 1;; esac
[ -n "$B" ] && [ -s "$B" ] && [ -f "$KC" ] || { echo "STOP: backup or collection not found on $V"; exit 1; }
cp -p "$B" "$KC.p15-new"; cmp "$B" "$KC.p15-new"; mv -f "$KC.p15-new" "$KC"; rm -rf "$K"; sync
echo "ok: P15AudioPlug taken out, the collection from before is back. Restart."
