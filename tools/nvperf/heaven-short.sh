#!/bin/bash
# heaven-short.sh <label> <libgpuprefer.dylib> [seconds=22]: the first scenes of Unigine Heaven (low quality, no tessellation, 1080p) on the T2000,
# as a quick check of a helper build in a heavy 64-bit OpenGL program. The full pass is tools/gpuprefer/heaven-bench.sh (~5 min).
ROOT=$(cd "$(dirname "$0")/../.." && pwd); B=$ROOT/build/gamebench/heaven-$1; rm -f "$B".*
pgrep -f heaven_x64.macos >/dev/null && { echo "Heaven is already open"; exit 1; }
( cd /Applications/Heaven.app/Contents/MacOS && DYLD_INSERT_LIBRARIES=$2 GPUPREFER_FRAMELOG=$B.csv exec ./heaven_x64.macos -data_path ../ -sound_app null -engine_config ../data/heaven_4.0.cfg \
  -system_script heaven/unigine.cpp -video_app opengl -video_mode -1 -video_width 1920 -video_height 1080 -video_fullscreen 1 -video_multisample 0 \
  -extern_define "PHORONIX,RELEASE,QUALITY_LOW,TESSELLATION_DISABLED" ) > "$B.log" 2>&1 &
for i in $(seq 1 70); do sleep 0.5; [ "$(wc -l < "$B.csv" 2>/dev/null || echo 0)" -gt 230 ] && break; done; sleep "${3:-22}"; screencapture -x -t jpg "$B.jpg"; pkill -f heaven_x64.macos; sleep 1; pkill -9 -f heaven_x64.macos
grep -ci "fallback to SW" "$B.log" | sed 's/^/software fallbacks: /'
python3 -I - "$B.csv" "$1" <<'PY'
import csv,sys
r=[x for x in csv.DictReader(open(sys.argv[1])) if x.get('swap_ms')]; t0=float(r[120]['t_ms']); v=sorted(float(x['interval_ms']) for x in r if 0<float(x['t_ms'])-t0<22000); n=len(v)
print("Heaven %-8s %5.1f fps  median %5.1f  p99 %5.1f  max %5.1f ms (%d frames)"%(sys.argv[2],1000*n/sum(v),v[n//2],v[int(n*.99)],v[-1],n))
PY
