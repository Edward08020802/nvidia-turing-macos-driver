#!/bin/bash
# sample.sh <out> [n=18] [maxload=4]: waits until the 1-min load average < maxload (at most 15 min), then logs one line every
# ~10 s: CPU package W / MHz / C (powermetrics), T2000 clocks, watts, pstate + gr busy (build/nvperf/nvperf), T2000 C (NVAccel), EC sensors and
# fans (p15fand state), battery mAh / mA / charger, dock-screen copied frames per second (NVRMFB dblbuf). Read-only; uses sudo.
# Written 2026-12-13 for the BOOST=apps before/after test.
out=$1; n=${2:-18}; maxload=${3:-4}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
end=$(( $(date +%s) + 900 ))
while :; do l=$(sysctl -n vm.loadavg | awk '{print $2}'); awk -v l=$l -v m=$maxload 'BEGIN{exit !(l<m)}' && break; [ $(date +%s) -gt $end ] && break; sleep 15; done
echo "# start $(date '+%F %T') load $(sysctl -n vm.loadavg) conf: $(grep -E '^BOOST=' /Library/GPUBundles/nvmtl/nvrm610.conf || echo none)" > "$out"
echo "time pkgW cpuMHz cpuT pstate gr% nvT ec78/79/7A/7C/7D/7E mode fan1 fan2 battmAh battmA ext frames/s gpcMHz memoryMHz gpuW" >> "$out"
for i in $(seq $n); do
  f0=$(sysctl -n debug.nvrmfb_dblbuf_frames 2>/dev/null || echo 0); t0=$(date +%s)
  pm=$(sudo powermetrics --samplers cpu_power,smc -i 7000 -n 1 2>/dev/null)
  w=$(echo "$pm" | awk -F': ' '/derived package power/{print $2}' | tr -d W)
  f=$(echo "$pm" | awk '/System Average frequency/{gsub(/[()]/,""); print $(NF-1)}')
  t=$(echo "$pm" | awk '/CPU die temperature/{print $4}')
  gpu=$("$ROOT/build/nvperf/nvperf" -c -n 1 2>/dev/null | awk -F, 'NR==2 {print "P"$2, $5, $3, $4, $7}')
  read -r state busy gpc mem gpuW <<< "$gpu"
  ps="${state:-?} ${busy:-?}"
  st=$(cat /var/run/p15fand.state 2>/dev/null)
  ec=$(echo "$st" | awk '/EC sensors/{print $4"/"$5"/"$6"/"$8"/"$9"/"$10}')
  md=$(echo "$st" | awk '/mode/{print ($4=="firmware")?"fw":"curve"}')
  f1=$(echo "$st" | awk '/^fan1/{print $3"/"$4}'); f2=$(echo "$st" | awk '/^fan1/{gsub(",","",$0); print $8"/"$9}')
  nv=$(ioreg -r -d1 -c NVAccel -w0 | grep -oE '"Temperature\(C\)"=[0-9]+' | head -1 | cut -d= -f2)
  b=$(ioreg -rn AppleSmartBattery -w0)
  cap=$(echo "$b" | grep -oE '"AppleRawCurrentCapacity" = [0-9]+' | awk '{print $3}')
  amp=$(echo "$b" | grep -oE '"InstantAmperage" = [0-9]+' | awk '{a=$3; if (a>9e18) a=a-18446744073709551616; printf "%d", a}')
  ext=$(echo "$b" | grep -oE '"ExternalConnected" = \w+' | awk '{print $3}')
  f1n=$(sysctl -n debug.nvrmfb_dblbuf_frames 2>/dev/null || echo 0); dt=$(( $(date +%s) - t0 ))
  echo "$(date +%H:%M:%S) $w $f $t $ps $nv $ec $md $f1 $f2 $cap $amp $ext $(( (f1n - f0) / (dt>0?dt:1) )) ${gpc:-?} ${mem:-?} ${gpuW:-?}" >> "$out"
done
echo "# end $(date '+%F %T')" >> "$out"
