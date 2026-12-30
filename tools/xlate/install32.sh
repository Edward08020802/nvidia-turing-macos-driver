#!/bin/bash
# install32.sh [<dylib>] | --undo | --status : the 3.2 version of install.sh. Puts our translator (the 2.9 GL fixes ported
# onto nullmoth's v3.2 translator: build/xlate/src32 branch v32-port, built by build/xlate/build32.sh into
# build/xlate/rel32-port/) into the installed NVMTL driver bundle, or puts the stock 3.2 one back.
# Refuses unless the plugin is the nullmoth 3.2 one (its __TEXT hash) and unless the file being replaced is the stock 3.2
# translator or a previous install of ours. The stock 3.2 file is kept in /Library/NullMoth/backup-xlate-stock-3.2/
# (written once). The bundle is re-sealed ad hoc afterwards, as nullmoth's installer does.
# Needs libgpuprefer built from tools/gpuprefer/gpuprefer.m of 2026-12-04 or later (GL kernel bridge finds the 3.2
# plugin by UUID) for the GL compute/tessellation fixes; the translator's own fixes work without it.
# Undo: install32.sh --undo (any boot). A nullmoth reinstall/update also puts the stock translator back.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=/Library/GPUBundles/NVMTLDriver.bundle
T=$B/Contents/MacOS/libnvmtl_translate.dylib
BK=/Library/NullMoth/backup-xlate-stock-3.2
STOCK_SHA=077a87417c725c7b366b5e4feb41739eaf94c28ed147b02e483d2183764b6eeb   # libnvmtl_translate.dylib of nullmoth-nvidia-3.2.tar.gz
# The plugin is identified by its LC_UUID, which signing does not change. (Until 2026-12-05 this was a hash of the first
# 0x19e000 bytes = __TEXT, which starts with the Mach-O header; the installed bundle's larger signature changes
# LINKEDIT's size there, so that pin, 169a18ec..., matched only the package copy and refused the installed plugin.)
# F0F48A54: nullmoth 3.2 as shipped. 63E96304: 3.2 + tools/nvmtl32/resset-noclasslist.patch (Messages crash fix).
# 20FD2AA7: + the lazy-AIR patch (2026-12-06). 6EB566D9: + tools/nvsurfin/surfin-ws.patch (installed 2026-12-17).
# 7535BE47 adds simulator-only IOSurface scheduling (tools/nvxsurf/publish.patch).
# 882CE805 adds the simulator partial-redraw fix (tools/nvxsurf/partial.patch, 2026-12-21).
# 58361242 adds the texture fixes (tools/nvtex, 2026-12-21); it needs the translator installed with it by tools/nvtex/install.sh.
# 4973F23A adds complete compute stage-in (tools/nvtess, 2026-12-22); it needs the translator installed with it by tools/nvtess/install.sh.
PLUGIN_UUIDS="F0F48A54-E1A8-38E7-9389-49AFAA38CE0C 63E96304-B413-3237-A3DA-0EDEF56F4279 20FD2AA7-EF5A-3232-BC19-E52E74DFB2C3 6EB566D9-2A1B-37BF-A2CE-D389ED56B0F2 7535BE47-E1B2-309A-8029-13FB574C013B 882CE805-F4F2-314E-8A1B-260828A05F0A 58361242-6F1B-3756-89B5-948B5918FBB3 4973F23A-6D85-333C-A5D6-B51BC51BED0C"
plugin_uuid() { otool -l "$B/Contents/MacOS/NVMTLDriver" | awk '/uuid/{print $2; exit}'; }
sha() { shasum -a 256 "$1" | cut -c1-64; }

status() {
  local s; s=$(sha "$T")
  if [ "$s" = "$STOCK_SHA" ]; then echo "translator: STOCK nullmoth 3.2 ($s)"
  elif [ -f "$BK/installed.sha256" ] && [ "$s" = "$(cat "$BK/installed.sha256")" ]; then echo "translator: OURS ($s, installed $(stat -f %Sm "$BK/installed.sha256"))"
  else echo "translator: UNKNOWN ($s)"; fi
  codesign --verify --strict "$B" 2>/dev/null && echo "bundle seal: verifies" || echo "bundle seal: DOES NOT verify"
}
reseal() { sudo codesign --force --sign - "$B" >/dev/null 2>&1 && codesign --verify --strict "$B" && echo "bundle re-sealed (ad hoc), seal verifies"; }

case "${1:-}" in
  --status) status; exit 0 ;;
  --undo)
    [ -f "$BK/libnvmtl_translate.dylib" ] || { echo "STOP: no stock backup in $BK"; exit 2; }
    [ "$(sha "$BK/libnvmtl_translate.dylib")" = "$STOCK_SHA" ] || { echo "STOP: the backup is not the stock 3.2 file"; exit 2; }
    sudo install -o root -g wheel -m 755 "$BK/libnvmtl_translate.dylib" "$T"
    sudo rm -f "$BK/installed.sha256"
    reseal; status; exit 0 ;;
esac

NEW=${1:-$ROOT/build/xlate/rel32-port/libnvmtl_translate.dylib}
[ -f "$NEW" ] || { echo "STOP: $NEW missing"; exit 2; }
case " $PLUGIN_UUIDS " in *" $(plugin_uuid) "*) ;; *) echo "STOP: NVMTLDriver ($(plugin_uuid)) is not a nullmoth 3.2 plugin these fixes were built for"; exit 2;; esac
cur=$(sha "$T")
if [ "$cur" != "$STOCK_SHA" ] && ! { [ -f "$BK/installed.sha256" ] && [ "$cur" = "$(cat "$BK/installed.sha256")" ]; }; then
  echo "STOP: the installed translator ($cur) is neither stock 3.2 nor ours; not replacing it"; exit 2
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
