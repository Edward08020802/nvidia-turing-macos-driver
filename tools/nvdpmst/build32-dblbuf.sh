#!/bin/bash
# NVRMFB.kext 3.2 + the DisplayPort MST fix (nvrmfb-mst.patch) + the copy-path double buffer (nvrmfb-dblbuf.patch)
#   -> build/nvdpmst32-dblbuf/NVRMFB.kext
#
# Why (2026-12-05): the P15 runs nullmoth 3.2 on the COPY path (256 MB BAR1 + the Intel iGPU rule out zero-copy flips), so
# NVAccel's CPU copies each frame straight into the buffer the dock monitor is scanning: tearing. Turing has no NVKMS
# vblank interrupt either. The patch points the copy at a second scan-out buffer and flips it on at vblank.
# It is OFF unless boot-arg nvfbdblbuf=1 or `sudo sysctl -w debug.nvrmfb_dblbuf=1`, so this kext with it off behaves as
# the MST build. Counters: sysctl debug.nvrmfb_dblbuf_*.
#
# Run build32.sh first (it prepares build/nvdpmst-src32/ogkm-620.70.06 and checks the toolchain reproduces the release).
# Install: NEW=build/nvdpmst32-dblbuf/NVRMFB.kext tools/nvdpmst/install32.sh (test starter only), then restart.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NM=$ROOT/ref/nullmoth-v3.2
W=$ROOT/build/nvdpmst-src32
OUT=$ROOT/build/nvdpmst32-dblbuf
PKG_PLIST=${NULLMOTH32_PKG:-$HOME/Downloads/nullmoth-3.2/x/pkgroot}/Library/Extensions/NVRMFB.kext/Contents/Info.plist

[ "$(git -C "$NM" describe --tags)" = v3.2 ] || { echo "STOP: $NM is not at v3.2"; exit 1; }
[ -f "$W/ogkm-620.70.06/.nm-patches" ] || { echo "STOP: run tools/nvdpmst/build32.sh first"; exit 1; }
[ -x "$W/stock/NVRMFB.kext/Contents/MacOS/NVRMFB" ] || [ -f "$W/stock/NVRMFB.kext/Contents/MacOS/NVRMFB" ] \
  || { echo "STOP: no stock reference build in $W/stock (run build32.sh first)"; exit 1; }
export OGKM=$W/ogkm-620.70.06

rm -rf "$W/kexts-dblbuf" "$W/dblbuf"; cp -R "$NM/kexts" "$W/kexts-dblbuf"
patch --fuzz=0 --no-backup-if-mismatch "$W/kexts-dblbuf/NVRMFB/fb/nvrm-fb.cpp" < "$ROOT/tools/nvdpmst/nvrmfb-mst.patch" >/dev/null
patch --fuzz=0 --no-backup-if-mismatch "$W/kexts-dblbuf/NVRMFB/fb/nvrm-fb.cpp" < "$ROOT/tools/nvdpmst/nvrmfb-dblbuf.patch" >/dev/null
bash "$NM/build/fb_build.sh" "$W/kexts-dblbuf" "$W/dblbuf" | tail -1
B=$W/dblbuf/NVRMFB.kext/Contents/MacOS/NVRMFB
diff <(nm -u "$W/stock/NVRMFB.kext/Contents/MacOS/NVRMFB" | sort) <(nm -u "$B" | sort) >/dev/null \
  || { echo "STOP: the patched kext imports different kernel symbols than the stock one:";
       diff <(nm -u "$W/stock/NVRMFB.kext/Contents/MacOS/NVRMFB" | sort) <(nm -u "$B" | sort) | head; exit 1; }
echo "ok: same kernel imports as the stock kext"
for s in nvrmfb_dblbuf nvrmfb_dblbuf_flush_us nvfbdblbuf "dblbuf: fb%u back buffer" "dblbuf: scanout reserve"; do
  strings "$B" | grep -c -- "$s" >/dev/null || { echo "STOP: marker '$s' missing from the build"; exit 1; }
done
echo "ok: double-buffer markers present"

rm -rf "$OUT"; mkdir -p "$OUT/NVRMFB.kext/Contents/MacOS"
cp "$B" "$OUT/NVRMFB.kext/Contents/MacOS/NVRMFB"
if [ -f "$PKG_PLIST" ]; then cp "$PKG_PLIST" "$OUT/NVRMFB.kext/Contents/Info.plist"
else cp /Library/Extensions/NVRMFB.kext/Contents/Info.plist "$OUT/NVRMFB.kext/Contents/Info.plist"; fi
plutil -lint "$OUT/NVRMFB.kext/Contents/Info.plist" >/dev/null
echo "built $OUT/NVRMFB.kext  md5 $(md5 -q "$OUT/NVRMFB.kext/Contents/MacOS/NVRMFB")  (not installed by this script)"
