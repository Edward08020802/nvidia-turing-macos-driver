#!/bin/bash
# build-noblack.sh: the installed NVAccel (build.sh) + nvaccel-noblack.patch -> build/nvdockpower/out-noblack/ (NVRM and NVRMFB are the
# installed ones, unchanged). Installs nothing: N=build/nvdockpower/out-noblack tools/nvdockpower/install.sh
#
# What it changes (only with the copy engine on, nvdockce=1): a frame is copied without the accelerator lock, because the thread that holds the
# lock is often waiting for this very frame (nvrm_noblack.h); that dropped up to 43% of the frames. A frame that cannot be copied keeps the previous picture on
# the panel: before nvdockce every 5th such frame in a row showed the surface's system memory, which nothing fills any more: black flashes
# whenever the CPU or GPU was busy (2026-12-27).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); D=$(cd "$HERE/../.." && pwd); B=$D/build/nvdockpower; W=$B/noblack; OUT=$B/out-noblack
NM=$D/ref/nullmoth-v3.2; OG=$D/build/nvrtd3-src/rm/ogkm-620.70.06; REF=${REF:-$B/out/NVAccel.kext}
[ -d "$B/src/srcnv" ] || { echo "STOP: run build.sh first"; exit 1; }
rm -rf "$W/ref" "$W/new"; mkdir -p "$W/ref" "$W/new"; cp -Rp "$B/src/srcnv" "$W/ref/srcnv"; cp -Rp "$B/src/srcnv" "$W/new/srcnv"
( cd "$W/new/srcnv" && patch -p1 --fuzz=0 --no-backup-if-mismatch < "$HERE/nvaccel-noblack.patch" >/dev/null ) || { echo "STOP: the patch does not apply"; exit 1; }
cc -Wall -Wextra -Werror -I"$W/new/srcnv" "$HERE/test-noblack.c" -o "$W/test" && "$W/test"
one() { OGKM=$OG NM_TAHOE=1 nice -n 19 bash "$NM/build/accel_build.sh" "$1/srcnv" "$1/accel26" > "$1/accel.log" 2>&1 || { tail -20 "$1/accel.log"; echo "STOP: $1"; return 1; }; }
one "$W/ref" & a=$!; one "$W/new" & b=$!; wait $a; wait $b
r=$W/ref/accel26/NVAccel.kext/Contents/MacOS/NVAccel; n=$W/new/accel26/NVAccel.kext/Contents/MacOS/NVAccel
[ "$(md5 -q "$r")" = "$(md5 -q "$REF/Contents/MacOS/NVAccel")" ] && echo "ok  without the patch: bit for bit $(basename "$REF") $(md5 -q "$r")" || { echo "STOP: the source does not rebuild $REF"; exit 1; }
diff <(nm -u "$r" | sort -u) <(nm -u "$n" | sort -u) && echo "ok  same imports" || { echo "STOP: imports changed"; exit 1; }
wr=$(grep -c ': warning:' "$W/ref/accel26/accel.err" || true); wn=$(grep -c ': warning:' "$W/new/accel26/accel.err" || true)
[ "$wn" -le "$wr" ] && echo "ok  no new warnings ($wn, before $wr)" || { echo "STOP: $wn warnings, before $wr"; grep ': warning:' "$W/new/accel26/accel.err" | tail; exit 1; }
rm -rf "$OUT"; mkdir -p "$OUT"; cp -R "$B/out/NVRM.kext" "$B/out/NVRMFB.kext" "$OUT/"; cp -R "$W/new/accel26/NVAccel.kext" "$OUT/"; cp "$REF/Contents/Info.plist" "$OUT/NVAccel.kext/Contents/Info.plist"
for k in NVRM NVAccel NVRMFB; do echo "$k $(md5 -q "$OUT/$k.kext/Contents/MacOS/$k") $(dwarfdump --uuid "$OUT/$k.kext/Contents/MacOS/$k" | awk '{print $2}')"; done
echo "Not installed."
