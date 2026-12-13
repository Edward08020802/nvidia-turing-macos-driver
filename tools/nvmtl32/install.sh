#!/bin/bash
# install.sh [--status | --undo]: puts the patched nullmoth 3.2 Metal plugin (build/nvmtl32/patched/NVMTLDriver, made by
# build.sh: 3.2 + resset-noclasslist.patch, the Messages crash fix of 2026-12-05) into the installed
# /Library/GPUBundles/NVMTLDriver.bundle, or the stock 3.2 binary back (--undo, any boot).
# Only NVMTLDriver and the bundle seal (_CodeSignature/CodeResources) change; the other bundle files (our translator
# included) stay. The new pair is made in a scratch copy of the installed bundle and signed there, then put in place with
# install(1), which unlinks the old file first: running apps and WindowServer keep the plugin they loaded, apps started
# afterwards get the new one. Nothing is re-signed in place. The stock binary is kept in /Library/NullMoth/backup-nvmtl32-stock/
# (written once). libgpuprefer is rebuilt and reinstalled first if it does not know the patched plugin's UUID (its GL
# kernel bridge works only with plugin builds it lists).
# Installing runs only from the TEST starter (kern.bootargs nvtest=1). A nullmoth reinstall/update puts the stock plugin back.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=/Library/GPUBundles/NVMTLDriver.bundle
X=$B/Contents/MacOS/NVMTLDriver
CR=$B/Contents/_CodeSignature/CodeResources
BK=/Library/NullMoth/backup-nvmtl32-stock
GP=/usr/local/lib/libgpuprefer.dylib
STOCK_UUID=F0F48A54-E1A8-38E7-9389-49AFAA38CE0C   # nullmoth 3.2 as shipped
NEW_UUID=63E96304-B413-3237-A3DA-0EDEF56F4279     # 3.2 + resset-noclasslist.patch (build.sh, 2026-12-05)
NEW=$ROOT/build/nvmtl32/patched/NVMTLDriver
uuid() { otool -l "$1" | awk '/uuid/{print $2; exit}'; }
knows() { [ "$(strings -a "$1" 2>/dev/null | grep -c "$2" || true)" -ge 1 ]; }   # no grep -q: SIGPIPE + pipefail

status() {
  local u; u=$(uuid "$X")
  case "$u" in $STOCK_UUID) echo "plugin: STOCK nullmoth 3.2 ($u)";; $NEW_UUID) echo "plugin: PATCHED 3.2 + resset fix ($u)";; *) echo "plugin: UNKNOWN ($u)";; esac
  codesign --verify --strict "$B" 2>/dev/null && echo "bundle seal: verifies" || echo "bundle seal: DOES NOT verify"
  [ -f "$GP" ] && { knows "$GP" "$NEW_UUID" && echo "libgpuprefer: knows the patched plugin" || echo "libgpuprefer: does NOT know the patched plugin (GL kernel bridge off with it)"; }
  [ -f "$BK/NVMTLDriver" ] && echo "stock backup: $BK ($(uuid "$BK/NVMTLDriver"))" || echo "stock backup: none yet"
}
put() {   # <NVMTLDriver binary>: sign it in a scratch copy of the installed bundle, then install binary + seal
  local T; T=$(mktemp -d "${TMPDIR:-/tmp}/nvmtl32.XXXXXX")
  cp -R "$B" "$T/NVMTLDriver.bundle"
  cp "$1" "$T/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"
  codesign -f -s - "$T/NVMTLDriver.bundle" 2>/dev/null && codesign --verify --strict "$T/NVMTLDriver.bundle" \
    || { echo "STOP: signing the staged bundle failed; nothing installed"; exit 2; }
  sudo install -o root -g wheel -m 644 "$T/NVMTLDriver.bundle/Contents/_CodeSignature/CodeResources" "$CR"
  sudo install -o root -g wheel -m 755 "$T/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" "$X"
  rm -rf "$T"
  codesign --verify --strict "$B" || { echo "WARNING: the installed bundle seal does not verify"; exit 2; }
}

case "${1:-}" in
  --status) status; exit 0 ;;
  --undo)
    [ -f "$BK/NVMTLDriver" ] && [ "$(uuid "$BK/NVMTLDriver")" = "$STOCK_UUID" ] || { echo "STOP: no stock 3.2 backup in $BK"; exit 2; }
    [ "$(uuid "$X")" = "$NEW_UUID" ] || { echo "STOP: the installed plugin is not our patched one; not touching it"; status; exit 2; }
    sudo -n true || { echo "STOP: sudo needs a password here"; exit 2; }
    put "$BK/NVMTLDriver"; echo "stock 3.2 plugin is back (apps started from now on use it)"; status; exit 0 ;;
  "") ;;
  *) echo "usage: install.sh [--status | --undo]"; exit 2 ;;
esac

[ "${NV_ANY_BOOT:-0}" = 1 ] || case " $(sysctl -n kern.bootargs) " in *" nvtest=1 "*) ;; *) echo "STOP: this is the EVERYDAY boot; run from \"macOS NVIDIA TEST (OpenCore)\""; exit 2;; esac
[ -f "$NEW" ] && [ "$(uuid "$NEW")" = "$NEW_UUID" ] || { echo "STOP: $NEW missing or not the expected build (run tools/nvmtl32/build.sh)"; exit 2; }
cur=$(uuid "$X")
[ "$cur" = "$STOCK_UUID" ] || [ "$cur" = "$NEW_UUID" ] || { echo "STOP: the installed plugin ($cur) is neither stock 3.2 nor ours"; exit 2; }
sudo -n true || { echo "STOP: sudo needs a password here"; exit 2; }
if [ ! -f "$BK/NVMTLDriver" ]; then
  [ "$cur" = "$STOCK_UUID" ] || { echo "STOP: no stock backup yet and the installed plugin is not stock"; exit 2; }
  sudo mkdir -p "$BK"; sudo cp -p "$X" "$BK/NVMTLDriver"; sudo cp -p "$CR" "$BK/CodeResources"
  echo "stock 3.2 plugin backed up to $BK"
fi
if [ -f "$GP" ] && ! knows "$GP" "$NEW_UUID"; then
  knows "$ROOT/tools/gpuprefer/gpuprefer.m" "$NEW_UUID" || { echo "STOP: tools/gpuprefer/gpuprefer.m does not list $NEW_UUID"; exit 2; }
  echo "== libgpuprefer: adding the patched plugin's UUID (tools/gpuprefer/install.sh)"
  "$ROOT/tools/gpuprefer/install.sh"
fi
put "$NEW"
echo "patched plugin installed (apps started from now on use it; running ones keep the old one until they quit)"
status
