#!/bin/bash
# heaven-bench.sh [label] [extra env NAME=value ...]: one unattended Unigine Heaven 4.0 benchmark pass on the T2000.
# Heaven's own automatic benchmark (extern define PHORONIX, as the Phoronix Test Suite runs it): fullscreen 1920x1080,
# OpenGL, no sound; it plays the 26 scenes once (~4-5 min) and quits by itself, printing its FPS/score in its log.
# Everything goes to build/heaven/<stamp>-<label>/:
#   frames.csv   one line per buffer swap (libgpuprefer GPUPREFER_FRAMELOG): interval and time blocked in the swap
#   engine.txt   Heaven stdout/stderr + NVMTL's per-submit timings (NVMTL_PERF_LOG=1, NVMTL_PROCESS_ENV=1)
#   gpumon.csv   NVAccel busy/temp, Intel busy, CPU temp every 2 s;  nvperf.csv  T2000 pstate every 1 s
#   power.txt    powermetrics (CPU frequency/power, thermal pressure) every 2 s (passwordless sudo)
#   summary.txt  frame-time statistics (tools/gpuprefer/framestats.py)
# HEAVEN_DEFINES=QUALITY_LOW,TESSELLATION_DISABLED (in this script's environment) adds Heaven's own setting defines.
# Extra NAME=value arguments are exported for the game process (e.g. GPUPREFER_OFF=1 for the Intel GPU,
# NVMTL_PERF_LOG=0 to measure without the per-submit logging).
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
label=${1:-run}; [ $# -gt 0 ] && shift
OUT=$ROOT/build/heaven/$(date +%Y%m%d-%H%M%S)-$label; mkdir -p "$OUT"
LIB=${GPUPREFER_LIB:-$ROOT/build/gpuprefer/libgpuprefer.dylib}
H=/Applications/Heaven.app/Contents/MacOS
pkill -f heaven_x64.macos 2>/dev/null; sleep 1

"$ROOT/tools/gpuprefer/gpumon.sh" 900 "$OUT/gpumon.csv" >/dev/null 2>&1 & MON=$!
"$ROOT/build/nvperf/nvperf" -i 1000 -c > "$OUT/nvperf.csv" 2>/dev/null & NVP=$!
sudo -n /usr/bin/powermetrics -i 2000 --samplers cpu_power,thermal > "$OUT/power.txt" 2>&1 & PWR=$!
{ pmset -g batt | head -2; sysctl -n kern.bootargs; } > "$OUT/system.txt"

start=$(date +%s)
(
  cd "$H" || exit 1
  export DYLD_INSERT_LIBRARIES=$LIB GPUPREFER_FRAMELOG=$OUT/frames.csv NVMTL_PROCESS_ENV=1 NVMTL_PERF_LOG=1
  for kv in "$@"; do export "$kv"; done
  exec ./heaven_x64.macos -data_path ../ -sound_app null -engine_config ../data/heaven_4.0.cfg \
    -system_script heaven/unigine.cpp -video_app opengl -video_mode -1 -video_width 1920 -video_height 1080 \
    -video_fullscreen 1 -video_multisample 0 -extern_define "PHORONIX,RELEASE${HEAVEN_DEFINES:+,$HEAVEN_DEFINES}"
) > "$OUT/engine.txt" 2>&1
rc=$?
echo "heaven exit $rc after $(( $(date +%s) - start )) s" >> "$OUT/system.txt"
kill $MON $NVP 2>/dev/null; sudo -n kill $PWR 2>/dev/null
cp "$HOME/Library/Application Support/Heaven/log.html" "$OUT/heaven-log.html" 2>/dev/null
python3 -I "$ROOT/tools/gpuprefer/framestats.py" "$OUT" | tee "$OUT/summary.txt"
echo "$OUT"
