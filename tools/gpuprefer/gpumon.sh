#!/bin/bash
# Log GPU load and temperatures every 2 s while a stress test runs (read-only, no sudo).
#   tools/gpuprefer/gpumon.sh [seconds] [csv]   default 1800 s, build/gpuprefer/gpumon-<stamp>.csv
# Columns: time, T2000 busy %, T2000 temp C, Intel busy %, CPU package temp C (SMC TC0P), Heaven running (0/1).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
dur=${1:-1800}
out=${2:-$HERE/../../build/gpuprefer/gpumon-$(date +%Y%m%d-%H%M%S).csv}
mkdir -p "$(dirname "$out")"
smc=$HERE/../../build/cputemp/smcdump
stat() { ioreg -r -d1 -c "$1" -w0 2>/dev/null | grep -oE "\"$2\"=[0-9]+" | head -1 | cut -d= -f2; }
echo "time,nv_busy,nv_temp,intel_busy,cpu_temp,heaven" > "$out"
end=$(( $(date +%s) + dur ))
while [ "$(date +%s)" -lt "$end" ]; do
  cpu=$([ -x "$smc" ] && "$smc" TC0P 2>/dev/null | awk '/^TC0P/{print $3; exit}')
  run=$(pgrep -f 'heaven_x64.macos' >/dev/null && echo 1 || echo 0)
  echo "$(date +%H:%M:%S),$(stat NVAccel 'Device Utilization %'),$(stat NVAccel 'Temperature\(C\)'),$(stat IntelAccelerator 'Device Utilization %'),${cpu:-},$run" >> "$out"
  sleep 2
done
echo "$out"
