#!/bin/bash
# install.sh [--status | --undo]: puts the faster H.264 decoder (build/nvdec264/libnvdec_h264_t2d_fast.dylib, made by
# build.sh and checked by test.sh) into /Library/GPUBundles/NVMTLDriver.bundle as libnvdec_h264_t2d.dylib, or the
# stock one back (--undo). Written 2026-12-18 (tools/nvdec264/README.md).
# Only that file and the bundle seal change (CodeResources, and NVMTLDriver's signature, which embeds the seal's hash:
# its code and UUID stay the same). The pair is signed in a scratch copy of the installed bundle and put in place with
# install(1), which unlinks the old file first: running apps keep the decoder they loaded. Apps load the new one at
# their next start (an app decoding H.264 in hardware, e.g. Relaydesk, or VTDecoderXPCService for Safari / QuickTime);
# no restart of the Mac is needed and WindowServer never loads this library. The bundle is ONE copy for both boots.
# A nullmoth reinstall or update puts the stock library back (then run this again, if the stock one is the same).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=${NVDEC264_BUNDLE:-/Library/GPUBundles/NVMTLDriver.bundle}   # override only for test runs on a copy
D=$B/Contents/MacOS/libnvdec_h264_t2d.dylib
X=$B/Contents/MacOS/NVMTLDriver
CR=$B/Contents/_CodeSignature/CodeResources
STOCK=fdfd6e9c356bb4eac42d6841d950db3545cb97e6bcb2b039132d190119a52de3   # nullmoth 3.2's libnvdec_h264_t2d.dylib
FAST=47c5c05eda5e1eb10bcfec952530f3617926b91d2fc32bfe7bb355f280e3b33a    # the build test.sh passed (2026-12-18 21:45)
NEW=$ROOT/build/nvdec264/libnvdec_h264_t2d_fast.dylib
BK=${NVDEC264_BACKUP:-/Library/NullMoth/backup-nvdec264-${STOCK:0:8}}
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
uuid() { otool -l "$1" | awk '/uuid/{print $2; exit}'; }
status() {
  case "$(sha "$D")" in
    $STOCK) echo "H.264 decoder: nullmoth's stock libnvdec_h264_t2d.dylib (${STOCK:0:8})";;
    $FAST) echo "H.264 decoder: the FAST build (${FAST:0:8}: 16-byte untile, sleeping wait, no staging copy)";;
    *) echo "H.264 decoder: UNKNOWN ($(sha "$D"))";;
  esac
  echo "plugin NVMTLDriver: $(uuid "$X")"
  codesign --verify --strict "$B" 2>/dev/null && echo "bundle seal: verifies" || echo "bundle seal: DOES NOT verify"
  [ -f "$BK/libnvdec_h264_t2d.dylib" ] && echo "backup: $BK ($(sha "$BK/libnvdec_h264_t2d.dylib" | cut -c1-8))" || echo "backup: none yet"
}
put() {   # <decoder dylib>: sign in a scratch copy of the installed bundle, then install dylib + seal + plugin signature
  local T; T=$(mktemp -d "${TMPDIR:-/tmp}/nvdec264.XXXXXX")
  cp -R "$B" "$T/NVMTLDriver.bundle"
  cp "$1" "$T/NVMTLDriver.bundle/Contents/MacOS/libnvdec_h264_t2d.dylib"
  codesign -f -s - "$T/NVMTLDriver.bundle" 2>/dev/null && codesign --verify --strict "$T/NVMTLDriver.bundle" \
    || { rm -rf "$T"; echo "STOP: signing the staged bundle failed; nothing installed"; exit 2; }
  [ "$(uuid "$T/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")" = "$(uuid "$X")" ] \
    || { rm -rf "$T"; echo "STOP: the staged plugin's UUID changed; nothing installed"; exit 2; }
  sudo install -o root -g wheel -m 755 "$T/NVMTLDriver.bundle/Contents/MacOS/libnvdec_h264_t2d.dylib" "$D"
  sudo install -o root -g wheel -m 644 "$T/NVMTLDriver.bundle/Contents/_CodeSignature/CodeResources" "$CR"
  sudo install -o root -g wheel -m 755 "$T/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" "$X"
  rm -rf "$T"
  codesign --verify --strict "$B" || { echo "WARNING: the installed bundle seal does not verify"; exit 2; }
}
case "${1:-}" in
  --status) status; exit 0 ;;
  --undo)
    [ -f "$BK/libnvdec_h264_t2d.dylib" ] && [ "$(sha "$BK/libnvdec_h264_t2d.dylib")" = "$STOCK" ] \
      || { echo "STOP: no backup of the stock decoder in $BK"; exit 2; }
    [ "$(sha "$D")" = "$FAST" ] || { echo "STOP: the installed decoder is not the fast build; not touching it"; status; exit 2; }
    sudo -n true || { echo "STOP: sudo needs a password here"; exit 2; }
    put "$BK/libnvdec_h264_t2d.dylib"; echo "stock decoder is back; apps load it at their next start"; status; exit 0 ;;
  "") ;;
  *) echo "usage: install.sh [--status | --undo]"; exit 2 ;;
esac
[ -f "$NEW" ] && [ "$(sha "$NEW")" = "$FAST" ] \
  || { echo "STOP: $NEW missing or not the tested build $FAST (rebuilt? run test.sh, then update FAST here)"; exit 2; }
cur=$(sha "$D")
[ "$cur" = "$FAST" ] && { echo "already installed"; status; exit 0; }
[ "$cur" = "$STOCK" ] || { echo "STOP: the installed decoder ($cur) is not the stock one this patch was made from"; exit 2; }
sudo -n true || { echo "STOP: sudo needs a password here"; exit 2; }
if [ ! -f "$BK/libnvdec_h264_t2d.dylib" ]; then
  sudo mkdir -p "$BK"
  sudo cp -p "$D" "$BK/libnvdec_h264_t2d.dylib"; sudo cp -p "$CR" "$BK/CodeResources"; sudo cp -p "$X" "$BK/NVMTLDriver"
  echo "stock decoder (and the seal / plugin as they were) backed up to $BK"
fi
put "$NEW"
echo "installed. Apps load the new decoder at their next start (quit and reopen Relaydesk)."
status
