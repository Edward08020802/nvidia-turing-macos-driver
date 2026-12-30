#!/bin/sh
# test.sh [dylib]: checks a libnvdec_h264_t2d build (default build/nvdec264/libnvdec_h264_t2d_fast.dylib) against the
# original library (build/nvdec264/libnvdec_h264_t2d.orig.dylib, kept by build.sh) and Apple's software decoder.
# Runs in this process only (vtharness registers the library for itself); installs nothing. Needs build.sh first.
#   - decoded pictures: every frame's SHA-256 must equal the original library's (bit for bit), on synthetic 1080p and
#     1000x562 streams (Apple's SW encoder), three crop variants (spscrop.py) and, if present, the recording of the real
#     Relaydesk stream (build/nvdec264/real/relaydesk.avcc, made with libvtinject.dylib NVDEC264_RECORD);
#     uncropped streams must also equal Apple's software decoder (with a left/top crop that decoder leaves the picture
#     at the coded origin, the NVDEC libraries apply the offset, so there only the original counts)
#   - the completion wait on its own (waittest: release, error, wrap-around, timeout)
#   - CPU per frame at 60 fps, original vs this build
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
O=$ROOT/build/nvdec264
LIB=${1:-$O/libnvdec_h264_t2d_fast.dylib}
ORIG=$O/libnvdec_h264_t2d.orig.dylib
H=$O/vtharness
W=$O/tests
mkdir -p "$W"
fail=0
q() { grep -v '^nvrm\|^registered\|^session'; }
[ -f "$W/synth1080.avcc" ] || "$H" --make "$W/synth1080.avcc" --size 1920x1080 --frames 300 | q
[ -f "$W/synth1008.avcc" ] || "$H" --make "$W/synth1008.avcc" --size 1000x562 --frames 120 | q
[ -f "$W/crop16.avcc" ] || python3 -I "$ROOT/tools/nvdec264/spscrop.py" "$W/synth1080.avcc" "$W/crop16.avcc" 8 0 4 4
[ -f "$W/crop2.avcc" ] || python3 -I "$ROOT/tools/nvdec264/spscrop.py" "$W/synth1080.avcc" "$W/crop2.avcc" 1 3 1 3
[ -f "$W/crop2small.avcc" ] || python3 -I "$ROOT/tools/nvdec264/spscrop.py" "$W/synth1008.avcc" "$W/crop2small.avcc" 3 2 5 2
streams="synth1080 synth1008 crop16 crop2 crop2small"
[ -f "$O/real/relaydesk.avcc" ] && { ln -sf "$O/real/relaydesk.avcc" "$W/real.avcc"; streams="$streams real"; }
for s in $streams; do
  "$H" --in "$W/$s.avcc" --decoder "$ORIG" --hashes "$W/$s.orig.txt" 2>&1 | q >/dev/null
  "$H" --in "$W/$s.avcc" --decoder "$LIB" --hashes "$W/$s.new.txt" 2>&1 | q >/dev/null
  n=$(wc -l < "$W/$s.orig.txt" | tr -d ' ')
  if [ "$n" -gt 0 ] && cmp -s "$W/$s.orig.txt" "$W/$s.new.txt"; then r="all $n frames equal the original library"
  else r="DIFFERS from the original library"; fail=1; fi
  case $s in crop*) ;; *)
    "$H" --in "$W/$s.avcc" --software --hashes "$W/$s.sw.txt" 2>&1 | q >/dev/null
    if [ "$(awk '{print $2, $4}' "$W/$s.sw.txt" | shasum)" = "$(awk '{print $2, $4}' "$W/$s.new.txt" | shasum)" ]; then
      r="$r and Apple's software decoder"
    else r="$r, but NOT Apple's software decoder"; fail=1; fi ;;
  esac
  echo "$s: $r"
done
clang -O1 -o "$O/waittest" "$ROOT/tools/nvdec264/waittest.c" && "$O/waittest" "$LIB" || fail=1
p=$W/synth1080.avcc; [ -f "$W/real.avcc" ] && p=$W/real.avcc
for l in "$ORIG" "$LIB"; do "$H" --in "$p" --decoder "$l" --perf --fps 60 2>&1 | q; done
[ $fail = 0 ] && echo "test.sh: PASS" || echo "test.sh: FAIL"
exit $fail
