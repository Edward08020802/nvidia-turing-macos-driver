#!/bin/bash
# install.sh [<dylib>] | --undo | --status : put a rebuilt nullmoth translator (libnvmtl_translate.dylib) into the
# installed NVMTL driver bundle, or put the stock one back. Every Metal client that loads the plugin picks it up when it
# starts (WindowServer at the next login/restart). The plugin keys its SPIR-V cache by the translator file's hash, so
# shaders translate once more after a change (first login after a restart can be slower).
#   default <dylib>: build/xlate/target-rel/release/libnvmtl_translate.dylib (the 2026-11-20 GL fixes, see HANDOFF.md);
#   the tessellation builds (stripped, @rpath id, signed): build/xlate/rel-tess/ (17:28, kernels read zero control
#   points) and build/xlate/rel-align/ (18:32, installed: misaligned bindings + packed control points fixed, needs the
#   18:32 libgpuprefer to move the bindings; see HANDOFF.md 2026-11-20 18:50)
# Refuses unless the plugin binary is the nullmoth 2.9 one these fixes were built and tested against, and unless the
# file being replaced is either the stock 2.9 translator or a previous install of ours. The stock file is kept in
# /Library/NullMoth/backup-xlate-stock/ (written once, never overwritten). The bundle is re-sealed ad hoc afterwards,
# as nullmoth's installer does for the bundles it edits.
# If WindowServer ever fails because of it: boot without the driver (EFI/OC/config.p15-before-everyday-nvidia.plist or
# the test starter with `nvtest-oc.sh --stage off`), then run `install.sh --undo`.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=/Library/GPUBundles/NVMTLDriver.bundle
T=$B/Contents/MacOS/libnvmtl_translate.dylib
BK=/Library/NullMoth/backup-xlate-stock
STOCK_SHA=4734dbfab7202c1ecacef060d06bc09227539b8d59f50e45317f0d1a32687287
# the plugin is identified by its __TEXT segment (code), which re-sealing the bundle does not change
PLUGIN_TEXT_SHA=16e463c8e7b66c0c63630c306b92029b5e501951aa496897cb5722a5c7cd62e0
plugin_text_sha() { head -c $((0x19d000)) "$B/Contents/MacOS/NVMTLDriver" | shasum -a 256 | cut -c1-64; }
sha() { shasum -a 256 "$1" | cut -c1-64; }

status() {
  local s; s=$(sha "$T")
  if [ "$s" = "$STOCK_SHA" ]; then echo "translator: STOCK nullmoth 2.9 ($s)"
  elif [ -f "$BK/installed.sha256" ] && [ "$s" = "$(cat "$BK/installed.sha256")" ]; then echo "translator: OURS ($s, installed $(stat -f %Sm "$BK/installed.sha256"))"
  else echo "translator: UNKNOWN ($s)"; fi
  codesign --verify --strict "$B" 2>/dev/null && echo "bundle seal: verifies" || echo "bundle seal: DOES NOT verify"
}
reseal() { sudo codesign --force --sign - "$B" >/dev/null 2>&1 && codesign --verify --strict "$B" && echo "bundle re-sealed (ad hoc), seal verifies"; }

case "${1:-}" in
  --status) status; exit 0 ;;
  --undo)
    [ -f "$BK/libnvmtl_translate.dylib" ] || { echo "STOP: no stock backup in $BK"; exit 2; }
    [ "$(sha "$BK/libnvmtl_translate.dylib")" = "$STOCK_SHA" ] || { echo "STOP: the backup is not the stock 2.9 file"; exit 2; }
    sudo install -o root -g wheel -m 755 "$BK/libnvmtl_translate.dylib" "$T"
    sudo rm -f "$BK/installed.sha256"
    reseal; status; exit 0 ;;
esac

NEW=${1:-$ROOT/build/xlate/target-rel/release/libnvmtl_translate.dylib}
[ -f "$NEW" ] || { echo "STOP: $NEW missing"; exit 2; }
[ "$(plugin_text_sha)" = "$PLUGIN_TEXT_SHA" ] || { echo "STOP: NVMTLDriver is not the nullmoth 2.9 plugin these fixes were built for"; exit 2; }
cur=$(sha "$T")
if [ "$cur" != "$STOCK_SHA" ] && ! { [ -f "$BK/installed.sha256" ] && [ "$cur" = "$(cat "$BK/installed.sha256")" ]; }; then
  echo "STOP: the installed translator ($cur) is neither stock 2.9 nor ours; not replacing it"; exit 2
fi
# every symbol the installed translator exports must still be there (the plugin dlsyms them); a new build may add some
# (2026-11-20 tessellation: nvmtl_translate_set_kernel_stage_in_ext, called by libgpuprefer, never by the plugin)
missing=$(comm -23 <(nm -gU "$T" | awk '{print $3}' | sort) <(nm -gU "$NEW" | awk '{print $3}' | sort))
[ -z "$missing" ] || { echo "STOP: $NEW lacks export(s) of the installed translator: $missing"; exit 2; }
codesign --verify "$NEW" 2>/dev/null || { echo "STOP: $NEW is not signed (codesign -f -s - it)"; exit 2; }
if [ ! -f "$BK/libnvmtl_translate.dylib" ]; then
  [ "$cur" = "$STOCK_SHA" ] || { echo "STOP: no stock backup yet and the installed file is not stock"; exit 2; }
  sudo mkdir -p "$BK"
  sudo cp -p "$T" "$BK/libnvmtl_translate.dylib"
  sudo cp -p "$B/Contents/_CodeSignature/CodeResources" "$BK/CodeResources"
  echo "stock translator backed up to $BK"
fi
sudo install -o root -g wheel -m 755 "$NEW" "$T"
sha "$T" | sudo tee "$BK/installed.sha256" >/dev/null
reseal
status
