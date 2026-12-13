#!/bin/bash
# Build nullmoth NVRM.kext + NVAccel.kext 2.9 with the T2000 runtime power-off patch (RTD3) -> build/nvrtd3/
#
# Why: the driver's own D3cold monitor (nvrtd3=1) never fires on this laptop: it counts every IOAccelerator client
# (macOS opens every GPU for every GUI app) and the nvfbstandby framebuffer. rtd3.patch makes it activity based (see
# HANDOFF.md 2026-11-27). Everything the patch adds runs only with nvrtd3=1 on the boot line (test starter).
#
# Inputs (local):
#   ref/nullmoth-nvidia-macos-driver        tag v2.9
#   ref/open-gpu-kernel-modules-620.70.06   NVIDIA's tree at tag 620.70.06 (sparse; src/nvidia added 2026-11-27 with
#                                           `git sparse-checkout add src/nvidia`)
# Stages (default: all):
#   rm       RM core + NVKMS archives (build_rm620.sh, build_kms620.sh) in build/nvrtd3-src/rm; skipped when present
#   stock    UNPATCHED NVRM and NVAccel (macOS 26) must reproduce the shipped 2.9 binaries bit for bit, else STOP:
#            a different compiler or header set would make the patched result untrustworthy
#   patched  apply tools/nvrtd3/rtd3.patch to a copy of kexts/NVRM, build both kexts, list kernel imports that changed
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NM=$ROOT/ref/nullmoth-nvidia-macos-driver
PRISTINE=$ROOT/ref/open-gpu-kernel-modules-620.70.06
W=$ROOT/build/nvrtd3-src
OUT=$ROOT/build/nvrtd3
OGKM=$W/rm/ogkm-620.70.06
NVRM_MD5=0075a2ccce943eca8bc4f4a1754756ed      # NVRM from nullmoth-nvidia-2.9 (= /Library/Extensions now)
ACCEL26_MD5=41c872c03924e1f6b59cebe224cd52aa   # Library/NullMoth/kexts/26/NVAccel.kext of the 2.9 package (installed)
export JOBS=${JOBS:-8}
stage=${1:-all}

[ "$(git -C "$NM" describe --tags)" = v2.9 ] || { echo "STOP: $NM is not at v2.9"; exit 1; }
[ "$(git -C "$PRISTINE" describe --tags)" = 620.70.06 ] || { echo "STOP: $PRISTINE is not at 620.70.06"; exit 1; }
[ -z "$(git -C "$PRISTINE" status --porcelain)" ] || { echo "STOP: $PRISTINE has local changes"; exit 1; }
[ -f "$PRISTINE/src/nvidia/Makefile" ] || { echo "STOP: $PRISTINE has no src/nvidia (git sparse-checkout add src/nvidia)"; exit 1; }

# What it takes to reproduce the 2.9 release archives (found 2026-11-27; without both, NVRM differs in 11 M bytes):
#  - NVKMS without -mfunction-return=thunk-extern: NVIDIA's Makefile adds it when `cc` accepts it (TEST_CC_ARG). Apple
#    clang 21 here does; the compiler the release archives were built with did not.
#  - both archives list their objects in `ls` order under a UTF-8 locale (the release shell), not the C locale.
reorder_archive() {   # <_out dir> <archive name>
  ( cd "$1" && LC_ALL=en_US.UTF-8 ls *.o > ../.objs-utf8.txt && rm -f "$2" &&
    xcrun libtool -static -o "$2" -filelist ../.objs-utf8.txt 2>/dev/null ) || { echo "STOP: re-archiving $1/$2 failed"; exit 1; }
}
if [ "$stage" = all ] || [ "$stage" = rm ]; then
  RMO=$OGKM/src/nvidia/_out/Darwin_x86_64; KMO=$OGKM/src/nvidia-modeset/_out/Darwin_x86_64
  if [ -f "$RMO/libnvkernel.a" ] && [ -f "$KMO/libnvkms.a" ] && [ -f "$W/rm/.release-layout" ]; then
    echo "rm: archives already built in $OGKM (release layout)"
  else
    mkdir -p "$W/rm"
    [ -f "$RMO/libnvkernel.a" ] || bash "$NM/build/build_rm620.sh" "$W/rm" "$PRISTINE" | tail -4
    [ -f "$RMO/libnvkernel.a" ] || { echo "STOP: libnvkernel.a was not built"; exit 1; }
    [ -f "$KMO/libnvkms.a" ] || bash "$NM/build/build_kms620.sh" "$W/rm" | tail -3
    [ -f "$KMO/libnvkms.a" ] || { echo "STOP: libnvkms.a was not built"; exit 1; }
    sed 's/ -mfunction-return=thunk-extern//' "$KMO/compile_cmds.sh" > "$KMO/compile_cmds.release.sh"
    rm -rf "$W/rm/kcmds-release"; mkdir -p "$W/rm/kcmds-release"
    awk -v d="$W/rm/kcmds-release" '{ f = d "/" NR ".sh"; print > f; close(f) }' "$KMO/compile_cmds.release.sh"
    n=$(wc -l < "$KMO/compile_cmds.release.sh" | tr -d ' ')
    ( cd "$OGKM/src/nvidia-modeset" && seq 1 "$n" | xargs -P "$JOBS" -I{} bash -c 'bash "'"$W/rm/kcmds-release"'/{}.sh" 2>/dev/null || echo "FAIL {}"' ) > "$W/rm/kfails-release.txt"
    [ ! -s "$W/rm/kfails-release.txt" ] || { echo "STOP: NVKMS recompile failed"; head -3 "$W/rm/kfails-release.txt"; exit 1; }
    reorder_archive "$KMO" libnvkms.a
    reorder_archive "$RMO" libnvkernel.a
    : > "$W/rm/.release-layout"
    echo "rm: NVKMS rebuilt without return thunks, both archives in release object order"
  fi
fi

build_pair() {   # <kexts/NVRM dir> <out dir>
  rm -rf "$2"; mkdir -p "$2"
  NVRM_PRISTINE_OGKM="$PRISTINE" bash "$NM/build/build_nvrm.sh" "$1" "$OGKM" "$2/nvrm" | tail -1
  OGKM="$OGKM" NM_TAHOE=1 bash "$NM/build/accel_build.sh" "$1" "$2/accel26" | tail -1
  [ -f "$2/nvrm/NVRM.kext/Contents/MacOS/NVRM" ] || { echo "STOP: no NVRM binary in $2"; exit 1; }
  [ -f "$2/accel26/NVAccel.kext/Contents/MacOS/NVAccel" ] || { echo "STOP: no NVAccel binary in $2"; exit 1; }
}

# The release NVRM.kext carries the package's Info.plist (CFBundleVersion 2.9; the repo's says 0.1) and an ad-hoc
# signature; NVAccel is unsigned. Ad-hoc signing is deterministic, so a release-shaped copy can be compared bit for bit.
PKG=$HOME/Downloads/nullmoth-2.9/pkgroot
release_shape() {   # <kexts out dir>: give NVRM.kext the package Info.plist + ad-hoc signature, NVAccel the package plist
  cp "$PKG/Library/Extensions/NVRM.kext/Contents/Info.plist" "$1/nvrm/NVRM.kext/Contents/Info.plist"
  codesign -s - --force "$1/nvrm/NVRM.kext" 2>/dev/null || { echo "STOP: ad-hoc signing NVRM failed"; exit 1; }
  cp "$PKG/Library/NullMoth/kexts/26/NVAccel.kext/Contents/Info.plist" "$1/accel26/NVAccel.kext/Contents/Info.plist"
}
[ -f "$PKG/Library/Extensions/NVRM.kext/Contents/Info.plist" ] || { echo "STOP: no 2.9 package at $PKG"; exit 1; }

if [ "$stage" = all ] || [ "$stage" = stock ]; then
  build_pair "$NM/kexts/NVRM" "$W/stock"
  release_shape "$W/stock"
  a=$(md5 -q "$W/stock/nvrm/NVRM.kext/Contents/MacOS/NVRM"); b=$(md5 -q "$W/stock/accel26/NVAccel.kext/Contents/MacOS/NVAccel")
  [ "$a" = "$NVRM_MD5" ] || { echo "STOP: unpatched NVRM is $a, the 2.9 release is $NVRM_MD5"; exit 1; }
  [ "$b" = "$ACCEL26_MD5" ] || { echo "STOP: unpatched NVAccel (26) is $b, the 2.9 release is $ACCEL26_MD5"; exit 1; }
  echo "ok: unpatched source reproduces the shipped NVRM and NVAccel 2.9 bit for bit"
fi

# The Metal plugin (NVMTLDriver.bundle). Release flags from build/build_plugin_release.sh; Vulkan headers from
# ref/Vulkan-Headers at v1.4.362 (the release used its Mesa tree's include/, an unmodified copy of these headers; the
# result is the installed binary bit for bit once both carry the same ad-hoc signature inside the bundle).
VKH=$ROOT/ref/Vulkan-Headers
PLUGIN_MD5=1f8dce7ef42722fc91daff7ec965c59e     # Contents/MacOS/NVMTLDriver of the 2.9 package (installed)
plugin_build() {   # <plugin source dir> <out binary>
  [ "$(git -C "$VKH" describe --tags 2>/dev/null)" = v1.4.362 ] || git -C "$VKH" checkout -q v1.4.362
  ( cd "$1" && xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -bundle -fobjc-arc -O1 -DNVMTL_RELEASE=1 \
      -Wno-protocol -Wno-incomplete-implementation -Werror=unguarded-availability-new -I"$VKH/include" -o "$2" \
      NVMTLDevice.m nvmtl_dlss.c dlss/elfhost.c dlss/lnxlibc.c -framework Foundation -framework Metal -framework IOSurface \
      -framework IOKit -framework CoreFoundation -framework MetalFX -liconv 2>"$2.err" ) || { echo "STOP: plugin did not compile"; grep ' error:' "$2.err" | head; exit 1; }
  [ "$(grep -c ': warning:' "$2.err")" = 0 ] || { echo "STOP: plugin build has warnings (the release has none)"; exit 1; }
}
# The base is the INSTALLED bundle, not the package's: its libnvmtl_translate.dylib is the shader-translator fix installed
# 2026-11-20 (memory gl-games-sw-fallback), and the bundle signature covers it - so the stock binary signed in the
# installed bundle is 1f8dce7e (installed), in the package bundle d2dafd2b (package). Same code either way.
plugin_bundle() {   # <binary> <out bundle>: the installed bundle with this binary, ad-hoc signed like the release
  rm -rf "$2"; cp -R /Library/GPUBundles/NVMTLDriver.bundle "$2" || { echo "STOP: cannot copy the installed plugin bundle"; exit 1; }
  cp "$1" "$2/Contents/MacOS/NVMTLDriver"; codesign -f -s - "$2" 2>/dev/null || { echo "STOP: signing the plugin bundle failed"; exit 1; }
}
if [ "$stage" = all ] || [ "$stage" = stock ]; then
  rm -rf "$W/plugin-stock"; mkdir -p "$W/plugin-stock"; cp -R "$NM/plugin" "$W/plugin-stock/src"
  plugin_build "$W/plugin-stock/src" "$W/plugin-stock/NVMTLDriver"
  plugin_bundle "$W/plugin-stock/NVMTLDriver" "$W/plugin-stock/NVMTLDriver.bundle"
  c=$(md5 -q "$W/plugin-stock/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")
  [ "$c" = "$PLUGIN_MD5" ] || [ "$c" = d2dafd2b4f0c796261eac5587742f6be ] || { echo "STOP: unpatched plugin is $c, the installed 2.9 one is $PLUGIN_MD5"; exit 1; }
  echo "ok: unpatched source reproduces the shipped NVMTLDriver 2.9 bit for bit"
fi

if [ "$stage" = all ] || [ "$stage" = patched ]; then
  [ -f "$W/stock/nvrm/imports.txt" ] && [ -f "$W/plugin-stock/NVMTLDriver" ] || { echo "STOP: run the stock stage first"; exit 1; }
  rm -rf "$OUT"; mkdir -p "$OUT"
  # kernel side: tools/nvrtd3/rtd3.patch (NVRM + NVAccel, in kexts/NVRM)
  if [ -f "$ROOT/tools/nvrtd3/rtd3.patch" ]; then
    rm -rf "$W/kexts"; mkdir -p "$W/kexts"; cp -R "$NM/kexts/NVRM" "$W/kexts/NVRM"
    ( cd "$W/kexts/NVRM" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$ROOT/tools/nvrtd3/rtd3.patch" >/dev/null ) \
      || { echo "STOP: rtd3.patch does not apply to v2.9"; exit 1; }
    mkdir -p "$OUT"; clang -Wall -Wextra -Werror -I "$W/kexts/NVRM" "$ROOT/tools/nvrtd3/test_activity.c" -o "$W/test_activity" \
      && "$W/test_activity" || { echo "STOP: the power-off decision test failed"; exit 1; }
    build_pair "$W/kexts/NVRM" "$W/patched"
    release_shape "$W/patched"
    echo "kernel imports added by the patch (NVRM):"
    comm -13 <(sort -u "$W/stock/nvrm/imports.txt") <(sort -u "$W/patched/nvrm/imports.txt") | sed 's/^/  + /'
    comm -23 <(sort -u "$W/stock/nvrm/imports.txt") <(sort -u "$W/patched/nvrm/imports.txt") | sed 's/^/  - /'
    cp -R "$W/patched/nvrm/NVRM.kext" "$W/patched/accel26/NVAccel.kext" "$OUT/"
    echo "built: $OUT/NVRM.kext ($(md5 -q "$OUT/NVRM.kext/Contents/MacOS/NVRM")), $OUT/NVAccel.kext ($(md5 -q "$OUT/NVAccel.kext/Contents/MacOS/NVAccel"))"
  else
    echo "kernel side: no tools/nvrtd3/rtd3.patch yet - not built"
  fi
  # Metal plugin: tools/nvrtd3/plugin-lazy.patch (lazy Vulkan device, active only with nvrtd3=1)
  rm -rf "$W/plugin-patched"; mkdir -p "$W/plugin-patched"; cp -R "$NM/plugin" "$W/plugin-patched/src"
  ( cd "$W/plugin-patched/src" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$ROOT/tools/nvrtd3/plugin-lazy.patch" >/dev/null ) \
    || { echo "STOP: plugin-lazy.patch does not apply to v2.9"; exit 1; }
  plugin_build "$W/plugin-patched/src" "$W/plugin-patched/NVMTLDriver"
  plugin_bundle "$W/plugin-patched/NVMTLDriver" "$OUT/NVMTLDriver.bundle"
  echo "built: $OUT/NVMTLDriver.bundle ($(md5 -q "$OUT/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"))"
fi
