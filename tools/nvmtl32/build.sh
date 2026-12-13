#!/bin/bash
# build.sh [stock|patched|all]: the nullmoth 3.2 Metal plugin (NVMTLDriver.bundle) with our P15 patches.
# Written 2026-12-05 for the Messages crash (resset-noclasslist.patch; HANDOFF entry of that day).
#   stock    plugin/ of ref/nullmoth-v3.2 (tag v3.2) unchanged. Must reproduce the INSTALLED binary bit for bit once
#            it is signed inside a copy of the installed bundle (its seal covers our translator dylib), else STOP.
#   patched  the same plus every patch in PATCHES below -> build/nvmtl32/patched/NVMTLDriver.bundle (install.sh puts it in)
# Flags = nullmoth's build/build_plugin_release.sh (minos 15.0, release flavour); Vulkan headers ref/Vulkan-Headers v1.4.362.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NM=$ROOT/ref/nullmoth-v3.2
VKH=$ROOT/ref/Vulkan-Headers
W=$ROOT/build/nvmtl32
PATCHES="resset-noclasslist.patch"
INSTALLED=/Library/GPUBundles/NVMTLDriver.bundle
STOCK_MD5=fb3d8baeb716d275f2c972ab96f5dbf3   # Contents/MacOS/NVMTLDriver installed 2026-12-05 14:38 (3.2 code, our bundle seal)
stage=${1:-all}

[ "$(git -C "$NM" describe --tags)" = v3.2 ] || { echo "STOP: $NM is not at v3.2"; exit 1; }
[ -z "$(git -C "$NM" status --porcelain plugin)" ] || { echo "STOP: $NM/plugin has local changes"; exit 1; }
[ "$(git -C "$VKH" describe --tags 2>/dev/null)" = v1.4.362 ] || { echo "STOP: $VKH is not at v1.4.362"; exit 1; }

plugin_build() {   # <plugin source dir> <out binary>
  ( cd "$1" && xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -bundle -fobjc-arc -O1 -DNVMTL_RELEASE=1 \
      -Wno-protocol -Wno-incomplete-implementation -Werror=unguarded-availability-new -I"$VKH/include" -o "$2" \
      NVMTLDevice.m nvmtl_dlss.c dlss/elfhost.c dlss/lnxlibc.c -framework Foundation -framework Metal -framework IOSurface \
      -framework IOKit -framework CoreFoundation -framework MetalFX -liconv 2>"$2.err" ) \
    || { echo "STOP: plugin did not compile"; grep ' error:' "$2.err" | head; exit 1; }
  [ "$(grep -c ': warning:' "$2.err" || true)" = 0 ] || { echo "STOP: plugin build has warnings (the release has none)"; grep ': warning:' "$2.err" | head; exit 1; }
  [ "$(vtool -show-build "$2" | awk '/minos/{print $2; exit}')" = 15.0 ] || { echo "STOP: minos is not 15.0"; exit 1; }
  [ "$(strings -a "$2" | grep -c 'NVMTL_FLAVOR=release' || true)" -ge 1 ] || { echo "STOP: not the release flavour"; exit 1; }   # no grep -q: SIGPIPE + pipefail
}
plugin_bundle() {  # <binary> <out bundle>: the installed bundle with this binary, ad-hoc sealed like the installed one
  rm -rf "$2"; cp -R "$INSTALLED" "$2" || { echo "STOP: cannot copy the installed plugin bundle"; exit 1; }
  cp "$1" "$2/Contents/MacOS/NVMTLDriver"
  codesign -f -s - "$2" 2>/dev/null && codesign --verify --strict "$2" || { echo "STOP: signing the plugin bundle failed"; exit 1; }
}

if [ "$stage" = all ] || [ "$stage" = stock ]; then
  echo "== stock 3.2 plugin (reproduction check)"
  rm -rf "$W/stock"; mkdir -p "$W/stock"; cp -R "$NM/plugin" "$W/stock/src"
  plugin_build "$W/stock/src" "$W/stock/NVMTLDriver"
  plugin_bundle "$W/stock/NVMTLDriver" "$W/stock/NVMTLDriver.bundle"
  c=$(md5 -q "$W/stock/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")
  [ "$c" = "$STOCK_MD5" ] || { echo "STOP: unpatched build signs to $c, the installed plugin is $STOCK_MD5 (not reproduced)"; exit 1; }
  echo "   ok  stock build = installed plugin bit for bit ($c)"
fi
if [ "$stage" = all ] || [ "$stage" = patched ]; then
  echo "== patched plugin: $PATCHES"
  [ -f "$W/stock/NVMTLDriver" ] || { echo "STOP: run the stock stage first"; exit 1; }
  rm -rf "$W/patched"; mkdir -p "$W/patched"; cp -R "$NM/plugin" "$W/patched/src"
  for p in $PATCHES; do
    ( cd "$W/patched/src" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$ROOT/tools/nvmtl32/$p" >/dev/null ) \
      || { echo "STOP: $p does not apply to v3.2"; exit 1; }
  done
  ! grep -q "objc_getClassList(" "$W/patched/src/NVMTLObjects.m" || { echo "STOP: objc_getClassList still in NVMTLObjects.m"; exit 1; }
  plugin_build "$W/patched/src" "$W/patched/NVMTLDriver"
  plugin_bundle "$W/patched/NVMTLDriver" "$W/patched/NVMTLDriver.bundle"
  B="$W/patched/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"
  echo "   ok  patched plugin md5 $(md5 -q "$B") uuid $(otool -l "$B" | awk '/uuid/{print $2; exit}')"
  echo "   imports: $(nm -u "$B" | grep -c .) undefined symbols (stock $(nm -u "$W/stock/NVMTLDriver" | grep -c .))"
  [ "$(nm -u "$B" | grep -c '_objc_getClassList$' || true)" = 0 ] || echo "   note: objc_getClassList still imported (another caller)"
fi
