#!/bin/bash
# build32.sh [stock|patched|all]: nullmoth 3.2 NVRM.kext + NVAccel.kext + Metal plugin with the T2000 runtime power-off
# (RTD3) port -> build/nvrtd3-32/. Written 2026-12-06 (the 2.9 version is build.sh; HANDOFF 2026-11-27 14:30 has the design).
#
# Why: 3.2's own D3cold monitor (nvrtd3=1, #672) still cannot fire on the P15: it calls the power resource's _OFF/_ON, which do
# nothing here (OSYS 0x03E8), and it counts every accelerator client as busy (43 GUI processes hold a full Vulkan device).
# rtd3-32.patch makes it activity based and uses \_SB.PCI0.PGOF/PGON; plugin-lazy32.patch makes the Metal plugin open its
# Vulkan device only when an app really uses the T2000. Everything new runs only with nvrtd3=1 on the boot line.
#
# Inputs (local):
#   ref/nullmoth-v3.2                      tag v3.2 (git worktree)
#   ref/open-gpu-kernel-modules-620.70.06  pristine (the 3.2 RM patch chain = 2.9's, so build.sh's RM archives are reused)
#   build/nvrtd3-src/rm                    RM core + NVKMS archives in release layout (tools/nvrtd3/build.sh rm)
#   ~/Downloads/nullmoth-3.2/x/pkgroot     the verified 3.2 package (Info.plists)
# Stages:
#   stock    UNPATCHED 3.2 NVRM/NVAccel must reproduce the installed (= package) binaries, and the plugin with only
#            tools/nvmtl32's patches must reproduce the installed plugin, else STOP. Two release quirks (found 2026-12-06):
#            - the shipped NVAccel was built from v3.2 WITHOUT its new log-rate cap (nvAccelLogGate); with
#              ship32-accel-nolograte.patch the tag source gives the shipped binary bit for bit, so that patch is the base
#            - the shipped NVRM's signature reservation is 16 KB smaller than local codesign makes: same UUID, same code;
#              compared with machocmp.py (signature + __LINKEDIT size taken out)
#   patched  + tools/nvrtd3/rtd3-32.patch (kexts/NVRM) and tools/nvrtd3/plugin-lazy32.patch (plugin)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NM=$ROOT/ref/nullmoth-v3.2
PRISTINE=$ROOT/ref/open-gpu-kernel-modules-620.70.06
VKH=$ROOT/ref/Vulkan-Headers
OGKM=$ROOT/build/nvrtd3-src/rm/ogkm-620.70.06
W=$ROOT/build/nvrtd3-src32
OUT=$ROOT/build/nvrtd3-32
PKG=${NULLMOTH32_PKG:-$HOME/Downloads/nullmoth-3.2/x/pkgroot}
INSTALLED_PLUGIN=/Library/GPUBundles/NVMTLDriver.bundle
NVRM_MD5=191abe20afcec8b7a5b2fc9109583dd3      # NVRM of the 3.2 package (= /Library/Extensions since 2026-12-05)
ACCEL26_MD5=312cd5700b9d41bef53d808ed785d8f0   # Library/NullMoth/kexts/26/NVAccel.kext of the 3.2 package (installed)
PLUGIN_MD5=b368d7f9e41effdf67325c47de78e0e4    # installed plugin: 3.2 + tools/nvmtl32 (UUID 63E96304), signed in its bundle
NVMTL32_PATCHES="resset-noclasslist.patch"
export JOBS=${JOBS:-8}
stage=${1:-all}

[ "$(git -C "$NM" describe --tags)" = v3.2 ] || { echo "STOP: $NM is not at v3.2"; exit 1; }
[ -z "$(git -C "$NM" status --porcelain kexts plugin)" ] || { echo "STOP: $NM has local changes"; exit 1; }
[ "$(git -C "$PRISTINE" describe --tags)" = 620.70.06 ] || { echo "STOP: $PRISTINE is not at 620.70.06"; exit 1; }
[ -f "$OGKM/src/nvidia/_out/Darwin_x86_64/libnvkernel.a" ] && [ -f "$OGKM/src/nvidia-modeset/_out/Darwin_x86_64/libnvkms.a" ] \
  && [ -f "$ROOT/build/nvrtd3-src/rm/.release-layout" ] || { echo "STOP: no RM archives; run tools/nvrtd3/build.sh rm"; exit 1; }
[ "$(git -C "$VKH" describe --tags 2>/dev/null)" = v1.4.362 ] || { echo "STOP: $VKH is not at v1.4.362"; exit 1; }
[ -f "$PKG/Library/Extensions/NVRM.kext/Contents/Info.plist" ] || { echo "STOP: no 3.2 package at $PKG"; exit 1; }

base_kexts() {   # <dest>: kexts/NVRM of v3.2 as shipped (= tag + ship32-accel-nolograte.patch)
  rm -rf "$1"; mkdir -p "$(dirname "$1")"; cp -R "$NM/kexts/NVRM" "$1"
  ( cd "$1" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$ROOT/tools/nvrtd3/ship32-accel-nolograte.patch" >/dev/null ) \
    || { echo "STOP: ship32-accel-nolograte.patch does not apply"; exit 1; }
}
build_pair() {   # <kexts/NVRM dir> <out dir>
  rm -rf "$2"; mkdir -p "$2"
  NVRM_PRISTINE_OGKM="$PRISTINE" bash "$NM/build/build_nvrm.sh" "$1" "$OGKM" "$2/nvrm" > "$2/nvrm.log" 2>&1 || true
  OGKM="$OGKM" NM_TAHOE=1 bash "$NM/build/accel_build.sh" "$1" "$2/accel26" > "$2/accel.log" 2>&1 || true
  [ -f "$2/nvrm/NVRM.kext/Contents/MacOS/NVRM" ] || { echo "STOP: no NVRM binary in $2"; tail -15 "$2/nvrm.log"; exit 1; }
  [ -f "$2/accel26/NVAccel.kext/Contents/MacOS/NVAccel" ] || { echo "STOP: no NVAccel binary in $2"; tail -15 "$2/accel.log"; exit 1; }
}
release_shape() {   # NVRM.kext gets the package Info.plist + ad-hoc signature, NVAccel the package plist (unsigned)
  cp "$PKG/Library/Extensions/NVRM.kext/Contents/Info.plist" "$1/nvrm/NVRM.kext/Contents/Info.plist"
  codesign -s - --force "$1/nvrm/NVRM.kext" 2>/dev/null || { echo "STOP: ad-hoc signing NVRM failed"; exit 1; }
  cp "$PKG/Library/NullMoth/kexts/26/NVAccel.kext/Contents/Info.plist" "$1/accel26/NVAccel.kext/Contents/Info.plist"
}
plugin_build() {   # <plugin source dir> <out binary>; flags = nullmoth's build_plugin_release.sh (as tools/nvmtl32/build.sh)
  ( cd "$1" && xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -bundle -fobjc-arc -O1 -DNVMTL_RELEASE=1 \
      -Wno-protocol -Wno-incomplete-implementation -Werror=unguarded-availability-new -I"$VKH/include" -o "$2" \
      NVMTLDevice.m nvmtl_dlss.c dlss/elfhost.c dlss/lnxlibc.c -framework Foundation -framework Metal -framework IOSurface \
      -framework IOKit -framework CoreFoundation -framework MetalFX -liconv 2>"$2.err" ) \
    || { echo "STOP: plugin did not compile"; grep ' error:' "$2.err" | head; exit 1; }
  [ "$(grep -c ': warning:' "$2.err" || true)" = 0 ] || { echo "STOP: plugin build has warnings"; grep ': warning:' "$2.err" | head; exit 1; }
}
plugin_bundle() {  # <binary> <out bundle>: the installed bundle (its seal covers our translator) with this binary
  rm -rf "$2"; cp -R "$INSTALLED_PLUGIN" "$2"; cp "$1" "$2/Contents/MacOS/NVMTLDriver"
  codesign -f -s - "$2" 2>/dev/null && codesign --verify --strict "$2" || { echo "STOP: signing the plugin bundle failed"; exit 1; }
}
plugin_src() {   # <dest>: 3.2 plugin + tools/nvmtl32 patches (+ extra patch files given after dest)
  local d=$1; shift
  rm -rf "$d"; mkdir -p "$(dirname "$d")"; cp -R "$NM/plugin" "$d"
  for p in $NVMTL32_PATCHES; do
    ( cd "$d" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$ROOT/tools/nvmtl32/$p" >/dev/null ) || { echo "STOP: $p does not apply"; exit 1; }
  done
  for p in "$@"; do
    ( cd "$d" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$p" >/dev/null ) || { echo "STOP: $(basename "$p") does not apply to 3.2+nvmtl32"; exit 1; }
  done
}

if [ "$stage" = all ] || [ "$stage" = stock ]; then
  echo "== stock 3.2 kexts (reproduction check)"
  base_kexts "$W/base/NVRM"
  build_pair "$W/base/NVRM" "$W/stock"
  release_shape "$W/stock"
  [ "$(md5 -q /Library/Extensions/NVRM.kext/Contents/MacOS/NVRM)" = "$NVRM_MD5" ] || { echo "STOP: the installed NVRM is not stock 3.2"; exit 1; }
  python3 -I "$ROOT/tools/nvrtd3/machocmp.py" "$W/stock/nvrm/NVRM.kext/Contents/MacOS/NVRM" /Library/Extensions/NVRM.kext/Contents/MacOS/NVRM >/dev/null \
    || { echo "STOP: unpatched NVRM differs from the 3.2 release in code (machocmp.py)"; exit 1; }
  b=$(md5 -q "$W/stock/accel26/NVAccel.kext/Contents/MacOS/NVAccel")
  [ "$b" = "$ACCEL26_MD5" ] || { echo "STOP: unpatched NVAccel (26) is $b, the 3.2 release is $ACCEL26_MD5"; exit 1; }
  echo "   ok  NVAccel 3.2 bit for bit, NVRM same code as shipped (signature aside)"
  echo "== installed plugin (3.2 + nvmtl32) reproduction check"
  plugin_src "$W/plugin-stock/src"
  plugin_build "$W/plugin-stock/src" "$W/plugin-stock/NVMTLDriver"
  plugin_bundle "$W/plugin-stock/NVMTLDriver" "$W/plugin-stock/NVMTLDriver.bundle"
  c=$(md5 -q "$W/plugin-stock/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")
  [ "$c" = "$PLUGIN_MD5" ] || { echo "STOP: plugin rebuild is $c, the installed one is $PLUGIN_MD5"; exit 1; }
  echo "   ok  plugin reproduced bit for bit"
fi

if [ "$stage" = all ] || [ "$stage" = patched ]; then
  [ -f "$W/stock/nvrm/imports.txt" ] && [ -f "$W/plugin-stock/NVMTLDriver" ] || { echo "STOP: run the stock stage first"; exit 1; }
  rm -rf "$OUT"; mkdir -p "$OUT"
  echo "== patched kexts: rtd3-32.patch"
  base_kexts "$W/kexts/NVRM"
  ( cd "$W/kexts/NVRM" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$ROOT/tools/nvrtd3/rtd3-32.patch" >/dev/null ) \
    || { echo "STOP: rtd3-32.patch does not apply to v3.2"; exit 1; }
  clang -Wall -Wextra -Werror -I "$W/kexts/NVRM" "$ROOT/tools/nvrtd3/test_activity.c" -o "$W/test_activity" \
    && "$W/test_activity" || { echo "STOP: the power-off decision test failed"; exit 1; }
  build_pair "$W/kexts/NVRM" "$W/patched"
  release_shape "$W/patched"
  for l in nvrm accel; do n=$(grep -c ': warning:' "$W/patched/$l.log" || true); s=$(grep -c ': warning:' "$W/stock/$l.log" || true)
    [ "$n" -le "$s" ] || { echo "STOP: $l build has $n warnings (stock $s)"; grep ': warning:' "$W/patched/$l.log" | head; exit 1; }; done
  echo "   kernel imports added by the patch (NVRM):"
  comm -13 <(sort -u "$W/stock/nvrm/imports.txt") <(sort -u "$W/patched/nvrm/imports.txt") | sed 's/^/     + /'
  comm -23 <(sort -u "$W/stock/nvrm/imports.txt") <(sort -u "$W/patched/nvrm/imports.txt") | sed 's/^/     - /'
  cp -R "$W/patched/nvrm/NVRM.kext" "$W/patched/accel26/NVAccel.kext" "$OUT/"
  echo "   built: NVRM $(md5 -q "$OUT/NVRM.kext/Contents/MacOS/NVRM"), NVAccel $(md5 -q "$OUT/NVAccel.kext/Contents/MacOS/NVAccel")"
  echo "== patched plugin: nvmtl32 + plugin-lazy32.patch"
  plugin_src "$W/plugin-patched/src" "$ROOT/tools/nvrtd3/plugin-lazy32.patch"
  plugin_build "$W/plugin-patched/src" "$W/plugin-patched/NVMTLDriver"
  plugin_bundle "$W/plugin-patched/NVMTLDriver" "$OUT/NVMTLDriver.bundle"
  B="$OUT/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"
  echo "   built: plugin $(md5 -q "$B") uuid $(otool -l "$B" | awk '/uuid/{print $2; exit}')"
fi
