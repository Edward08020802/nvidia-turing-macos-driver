#!/bin/bash
# build.sh: the installed NVRM + NVAccel (3.2 + tools/nvrtd3/rtd3-32.patch) and NVRMFB (3.2 + tools/nvdpmst mst + dblbuf) with the
# dock power change on top (nvrm-dockce.patch, nvrmfb-dockce.patch) -> build/nvdockpower/out/. About 15 s, installs nothing.
#
# What it changes (all OFF until boot-arg nvdockce=1 or the two sysctls, so the kexts behave as the installed ones):
#   debug.nvaccel_scanout_ce=1     a frame for the dock monitor goes VRAM -> scan-out buffer in one copy-engine run. Before: VRAM -> staging
#                                  (CPU spinning), staging -> surface (CPU), surface -> VRAM over PCIe (CPU).
#   debug.nvrmfb_dblbuf_quiet=1    the wait for a flip sleeps until just before the vblank instead of looking every 250 us
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); D=$(cd "$HERE/../.." && pwd); W=$D/build/nvdockpower; OUT=$W/out
NM=$D/ref/nullmoth-v3.2; OG=$D/build/nvrtd3-src/rm/ogkm-620.70.06; PR=$D/ref/open-gpu-kernel-modules-620.70.06
PKG=${NULLMOTH32_PKG:-$HOME/Downloads/nullmoth-3.2/x/pkgroot}; X=/Library/Extensions; export JOBS=${JOBS:-4}
[ "$(git -C "$NM" describe --tags)" = v3.2 ] && [ -z "$(git -C "$NM" status --porcelain kexts)" ] || { echo "STOP: $NM is not a clean v3.2"; exit 1; }
ap() { ( cd "$1" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$2" >/dev/null ) || { echo "STOP: $(basename "$2") does not apply"; exit 1; }; }
nvrm_src() { rm -rf "$1"; mkdir -p "$(dirname "$1")"; cp -R "$NM/kexts/NVRM" "$1"; ap "$1" "$D/tools/nvrtd3/ship32-accel-nolograte.patch"; ap "$1" "$D/tools/nvrtd3/rtd3-32.patch"; }
fb_src() { rm -rf "$1"; mkdir -p "$(dirname "$1")"; cp -R "$NM/kexts" "$1"
  for p in nvrmfb-mst nvrmfb-dblbuf; do patch --fuzz=0 --no-backup-if-mismatch "$1/NVRMFB/fb/nvrm-fb.cpp" < "$D/tools/nvdpmst/$p.patch" >/dev/null || { echo "STOP: $p.patch"; exit 1; }; done; }
pair() { # <src root> : NVRM, NVAccel, NVRMFB side by side
  NVRM_PRISTINE_OGKM=$PR bash "$NM/build/build_nvrm.sh" "$1/srcnv" "$OG" "$1/nvrm" > "$1/nvrm.log" 2>&1 & local a=$!
  OGKM=$OG NM_TAHOE=1 bash "$NM/build/accel_build.sh" "$1/srcnv" "$1/accel26" > "$1/accel.log" 2>&1 & local b=$!
  OGKM=$D/build/nvdpmst-src32/ogkm-620.70.06 bash "$NM/build/fb_build.sh" "$1/kexts" "$1/fb" > "$1/fb.log" 2>&1 & local c=$!
  wait $a || { tail -20 "$1/nvrm.log"; echo "STOP: NVRM"; exit 1; }; wait $b || { tail -20 "$1/accel.log"; echo "STOP: NVAccel"; exit 1; }
  wait $c || { tail -20 "$1/fb.log"; echo "STOP: NVRMFB"; exit 1; }
  cp "$PKG/Library/Extensions/NVRM.kext/Contents/Info.plist" "$1/nvrm/NVRM.kext/Contents/Info.plist"; codesign -s - --force "$1/nvrm/NVRM.kext" 2>/dev/null
  cp "$PKG/Library/NullMoth/kexts/26/NVAccel.kext/Contents/Info.plist" "$1/accel26/NVAccel.kext/Contents/Info.plist"
  cp "$PKG/Library/Extensions/NVRMFB.kext/Contents/Info.plist" "$1/fb/NVRMFB.kext/Contents/Info.plist"; }
bin() { case $2 in NVRM) echo "$1/nvrm/NVRM.kext";; NVAccel) echo "$1/accel26/NVAccel.kext";; NVRMFB) echo "$1/fb/NVRMFB.kext";; esac; }
echo "== decision tests"
rm -rf "$W/src" "$W/ref"; mkdir -p "$W/src" "$W/ref"
nvrm_src "$W/ref/srcnv"; fb_src "$W/ref/kexts"; nvrm_src "$W/src/srcnv"; fb_src "$W/src/kexts"
ap "$W/src/srcnv" "$HERE/nvrm-dockce.patch"; ap "$W/src/kexts" "$HERE/nvrmfb-dockce.patch"
cc -Wall -Wextra -Werror -I"$W/src/srcnv" -I"$W/src/kexts/NVRMFB" "$HERE/test.c" -o "$W/test" && "$W/test"
echo "== unmodified build must reproduce the reference kexts"
pair "$W/ref"
REF=${REF:-$X}   # after installing: REF=<the backup folder install.sh printed>
for k in NVRM NVAccel NVRMFB; do [ "$(md5 -q "$(bin "$W/ref" $k)/Contents/MacOS/$k")" = "$(md5 -q "$REF/$k.kext/Contents/MacOS/$k")" ] \
  && echo "   ok  $k bit for bit" || { echo "STOP: unmodified $k differs from $REF"; exit 1; }; done
echo "== with the change"
pair "$W/src"; rm -rf "$OUT"; mkdir -p "$OUT"
for k in NVRM NVAccel NVRMFB; do
  n=$(bin "$W/src" $k)/Contents/MacOS/$k; r=$(bin "$W/ref" $k)/Contents/MacOS/$k
  diff <(nm -u "$r" | sort -u) <(nm -u "$n" | sort -u) >/dev/null || { echo "   imports of $k changed:"; diff <(nm -u "$r" | sort -u) <(nm -u "$n" | sort -u) || true; }
  cp -R "$(bin "$W/src" $k)" "$OUT/"; echo "   built $k $(md5 -q "$OUT/$k.kext/Contents/MacOS/$k") $(dwarfdump --uuid "$OUT/$k.kext/Contents/MacOS/$k" | awk '{print $2}')"; done
for l in nvrm accel fb; do a=$(cat "$W/ref/$l.log" "$W/ref"/*/*.err 2>/dev/null | grep -c ': warning:' || true); b=$(cat "$W/src/$l.log" "$W/src"/*/*.err 2>/dev/null | grep -c ': warning:' || true)
  [ "$b" -le "$a" ] || { echo "STOP: $l has $b warnings, unmodified $a"; cat "$W/src"/*/*.err | grep ': warning:' | sort | uniq | head; exit 1; }; done
echo "ok: no new warnings. Not installed."
