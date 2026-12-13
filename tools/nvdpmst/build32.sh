#!/bin/bash
# Rebuild nullmoth's NVRMFB.kext 3.2 with the DisplayPort MST fix (nvrmfb-mst.patch) -> build/nvdpmst/NVRMFB.kext
#
# Why: a monitor behind the Lenovo USB-C dock (an MST hub) is a "dynamic" NVKMS display. NVKMS names its handle only in
# the DYNAMIC_DPY_CONNECTED event; stock NVRMFB 2.9 drops that handle and rescans getDisplays, which never lists it.
#
# Inputs (all local, nothing is downloaded here):
#   ref/nullmoth-nvidia-macos-driver            tag v3.2 (source, worktree of NVRMFB + its own build/fb_build.sh)
#   ref/open-gpu-kernel-modules-620.70.06       NVIDIA's tree at tag 620.70.06, sparse (src/nvidia-modeset, src/common,
#                                               src/nvidia/arch/nvalloc/unix/include); fetched 2026-11-13 with
#       git clone --depth 1 --branch 620.70.06 --filter=blob:none --sparse https://github.com/NVIDIA/open-gpu-kernel-modules
#       git sparse-checkout set src/nvidia-modeset src/common src/nvidia/arch/nvalloc/unix/include
# Check built in: the UNPATCHED source must reproduce the shipped 2.9 binary bit for bit (md5 below) before the patched
# one is built. If that fails, the headers or the compiler differ from the release build: do not install the result.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NM=$ROOT/ref/nullmoth-v3.2
OGKM_SRC=$ROOT/ref/open-gpu-kernel-modules-620.70.06
W=$ROOT/build/nvdpmst-src32
OUT=$ROOT/build/nvdpmst32
STOCK_MD5=a350be3133e19379b5aedd42091de8a9          # NVRMFB from nullmoth-nvidia-3.2.tar.gz
PKG_PLIST=${NULLMOTH32_PKG:-$HOME/Downloads/nullmoth-3.2/x/pkgroot}/Library/Extensions/NVRMFB.kext/Contents/Info.plist

[ "$(git -C "$NM" describe --tags)" = v3.2 ] || { echo "STOP: $NM is not at v3.2"; exit 1; }
[ -d "$OGKM_SRC/src/nvidia-modeset/kapi/interface" ] || { echo "STOP: $OGKM_SRC missing (see the header of this script)"; exit 1; }

# NVIDIA tree + nullmoth's patch chain (only 620-color-range touches a header NVRMFB sees; the RM-only patch is skipped
# because src/nvidia is not in the sparse tree)
if [ ! -f "$W/ogkm-620.70.06/.nm-patches" ]; then
  rm -rf "$W/ogkm-620.70.06"; mkdir -p "$W"
  rsync -a --exclude .git "$OGKM_SRC/" "$W/ogkm-620.70.06/"
  : > "$W/ogkm-620.70.06/.nm-patches"
  for f in "$NM"/kexts/NVRM/patches/*.patch; do
    for root in "" src/nvidia-modeset; do
      if ( cd "$W/ogkm-620.70.06/$root" && patch -p1 --fuzz=0 --dry-run < "$f" >/dev/null 2>&1 &&
           patch -p1 --fuzz=0 --no-backup-if-mismatch < "$f" >/dev/null ); then
        basename "$f" >> "$W/ogkm-620.70.06/.nm-patches"; break
      fi
    done
  done
fi
grep -q 620-color-range.patch "$W/ogkm-620.70.06/.nm-patches" || { echo "STOP: 620-color-range.patch did not apply"; exit 1; }

export OGKM=$W/ogkm-620.70.06
# 1. unpatched: must be the shipped binary
rm -rf "$W/stock"
bash "$NM/build/fb_build.sh" "$NM/kexts" "$W/stock" | tail -1
got=$(md5 -q "$W/stock/NVRMFB.kext/Contents/MacOS/NVRMFB")
[ "$got" = "$STOCK_MD5" ] || { echo "STOP: unpatched build is $got, the 3.2 release is $STOCK_MD5 (toolchain/headers differ)"; exit 1; }
echo "ok: unpatched source reproduces the shipped NVRMFB 3.2 bit for bit"

# 2. patched
rm -rf "$W/kexts" "$W/mst"; cp -R "$NM/kexts" "$W/kexts"
patch --fuzz=0 --no-backup-if-mismatch "$W/kexts/NVRMFB/fb/nvrm-fb.cpp" < "$ROOT/tools/nvdpmst/nvrmfb-mst.patch" >/dev/null
bash "$NM/build/fb_build.sh" "$W/kexts" "$W/mst" | tail -1
diff <(nm -u "$W/stock/NVRMFB.kext/Contents/MacOS/NVRMFB" | sort) <(nm -u "$W/mst/NVRMFB.kext/Contents/MacOS/NVRMFB" | sort) >/dev/null \
  || { echo "STOP: the patched kext imports different kernel symbols than the stock one"; exit 1; }
echo "ok: same kernel imports as the stock kext"

rm -rf "$OUT"; mkdir -p "$OUT/NVRMFB.kext/Contents/MacOS"
cp "$W/mst/NVRMFB.kext/Contents/MacOS/NVRMFB" "$OUT/NVRMFB.kext/Contents/MacOS/NVRMFB"
# the release stamps version 2.9 into Info.plist (the repository says 0.1); NVAccel/NVRMAGDC were linked against 2.9
if [ -f "$PKG_PLIST" ]; then cp "$PKG_PLIST" "$OUT/NVRMFB.kext/Contents/Info.plist"
else cp /Library/Extensions/NVRMFB.kext/Contents/Info.plist "$OUT/NVRMFB.kext/Contents/Info.plist"; fi
plutil -lint "$OUT/NVRMFB.kext/Contents/Info.plist" >/dev/null
echo "built $OUT/NVRMFB.kext  md5 $(md5 -q "$OUT/NVRMFB.kext/Contents/MacOS/NVRMFB")  (install: not installed by this script)"
