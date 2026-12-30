#!/bin/bash
# gamebench.sh <label> <hl|portal|portal-play> [secs=10] [NAME=value ...]: one unattended run of Half-Life or Portal on the T2000 through mac32
# (frame limit and vsync off), then frame times, GPU clocks/busy and process CPU. NAME=value goes into the game's environment
# (NVRM_610_BOOST=1, DYLD-free NVMTL_* knobs, GPUPREFER_*). PROFILE=1 in this script's environment also writes a `sample` of the game, SHOT=0 takes no picture.
# Output: build/gamebench/<label>-<game>.{csv,gpu,log,jpg,sample}. The game is killed at the end, so it never rewrites its settings.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd); M32="$HOME/32 Bit Games/mac32/bin/mac32"; O=$ROOT/build/gamebench
label=$1 game=$2; secs=${3:-10}; shift; shift; [ $# -gt 0 ] && shift
B=$O/$label-$game; rm -f "$B".*; proc="Mac32.app/Contents/MacOS/mac32"
pgrep -f "$proc" >/dev/null && { echo "a mac32 game is already open"; exit 1; }
case $game in
  hl) app=Half-Life; args=(+fps_max 1000 +gl_vsync 0 +load quick); ready=300 ;;
  portal) app=Portal; args=(+mat_vsync 0 +fps_max 1000 +map testchmb_a_00); ready=900 ;;
  portal-play) app=Portal; args=(+map testchmb_a_00); ready=700 ;;   # with the game's own settings (vsync, frame limit)
  *) echo "game: hl, portal or portal-play"; exit 2 ;;
esac
HS="$HOME/Library/Application Support/Steam/steamapps/common/Half-Life/valve/SAVE"; before=$(ls "$HS" 2>/dev/null)
( export GPUPREFER_FRAMELOG=$B.csv; for kv in "$@"; do export "$kv"; done; exec "$M32" run --log "$B.log" "$app" "${args[@]}" ) >/dev/null 2>&1 &
for i in $(seq 1 180); do sleep 0.5; [ "$(wc -l < "$B.csv" 2>/dev/null || echo 0)" -gt $ready ] && break
  [ $i -gt 10 ] && ! pgrep -qf "$proc" && { echo "$label: game ended early"; exit 1; }; done
sleep 3
pid=$(pgrep -f "$proc" | head -1); now() { python3 -c 'import time;print(time.clock_gettime(time.CLOCK_MONOTONIC_RAW)*1000)'; }
cpu() { ps -o cputime= -p "$pid" | awk -F: '{print $1*60+$2}'; }
t0=$(now); c0=$(cpu); "$ROOT/build/nvperf/nvperf" -i 500 -n $((secs*2-1)) > "$B.gpu" 2>/dev/null &
[ "${PROFILE:-0}" = 1 ] && { sleep 1; sample "$pid" $((secs>5?4:2)) 1 -file "$B.sample" >/dev/null 2>&1; } &
sleep $((secs/2)); [ "${SHOT:-1}" = 1 ] && screencapture -x -t jpg "$B.jpg"; sleep $((secs-secs/2)); t1=$(now); c1=$(cpu)
{ kill "$pid"; sleep 1; kill -9 "$pid"; wait; } 2>/dev/null
# Half-Life unpacks a save into *.HL1-3 files and clears them when it quits by itself; remove those this run left
[ "$game" = hl ] && for f in "$HS"/*.HL[123]; do [ -e "$f" ] && ! grep -qxF "$(basename "$f")" <<<"$before" && rm -f "$f"; done
python3 -I - "$B" "$t0" "$t1" "$c0" "$c1" "$label $game" <<'PY'
import sys,csv,re
b,t0,t1,c0,c1,l=sys.argv[1],*map(float,sys.argv[2:6]),sys.argv[6]
r=[x for x in csv.DictReader(open(b+'.csv')) if x.get('swap_ms') and t0<float(x['t_ms'])<t1]
iv=sorted(float(x['interval_ms']) for x in r); sw=[float(x['swap_ms']) for x in r]; n=len(iv)
if not n: sys.exit(l+': no frames')
g=open(b+'.gpu').read(); mhz=[int(x) for x in re.findall(r'gpc\s+(\d+)',g)]; gr=[float(x) for x in re.findall(r'gr\s+([\d.]+)',g)]; w=[float(x) for x in re.findall(r'power\s+([\d.]+)',g)]; ps=re.findall(r'  (P\d+)',g)
avg=lambda a:sum(a)/max(1,len(a))
print("%-22s %5.1f fps  median %5.2f  p99 %5.1f  max %5.1f ms  in swap %5.2f ms | GPU %4.0f MHz %s busy %3.0f%% %4.1f W | CPU %3.0f%%"%(l,1000*n/sum(iv),iv[n//2],iv[int(n*.99)],iv[-1],avg(sw),avg(mhz),'/'.join(sorted(set(ps))),avg(gr),avg(w),100*(c1-c0)*1000/(t1-t0)))
PY
