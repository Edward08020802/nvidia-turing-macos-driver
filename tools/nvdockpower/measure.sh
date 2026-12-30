#!/bin/bash
# measure.sh [label] [seconds=30]: what the dock monitor costs right now, one line per value. Read-only (sudo for powermetrics).
# Appends to build/nvdockpower/measure.csv, so runs with the change off and on can be compared: compare the per-frame values,
# the screen content (frames/s) differs from run to run.
D=$(cd "$(dirname "$0")/../.." && pwd); L=${1:-now}; S=${2:-30}; T=$(mktemp -d)
snap() { sysctl debug 2>/dev/null | grep -E '^debug\.nv' > "$1"; ps -M -p 0 >/dev/null 2>&1; }
snap "$T/a"; t0=$(python3 -c 'import time;print(time.time())')
sudo -n powermetrics --samplers tasks,cpu_power,interrupts -i $((S*1000)) -n 1 > "$T/pm" 2>/dev/null &
"$D/build/nvperf/nvperf" -c -i 1000 -n "$S" > "$T/gpu" 2>/dev/null; wait
snap "$T/b"; t1=$(python3 -c 'import time;print(time.time())')
sudo -n spindump -notarget 4 5 -o "$T/spin" >/dev/null 2>&1
python3 - "$T" "$L" "$t0" "$t1" "$D/build/nvdockpower/measure.csv" <<'P'
import csv,os,re,sys,time
T,label,t0,t1,out=sys.argv[1],sys.argv[2],float(sys.argv[3]),float(sys.argv[4]),sys.argv[5]
def rd(f): return {k:int(v) for k,_,v in (l.strip().partition(': ') for l in open(f)) if re.fullmatch(r'-?\d+',v)}
a,b=rd(T+'/a'),rd(T+'/b'); dt=t1-t0; rate=lambda k:(b.get(k,0)-a.get(k,0))/dt
g=[r for r in csv.DictReader(open(T+'/gpu'))]; av=lambda k:sum(float(r[k]) for r in g)/max(len(g),1)
pm=open(T+'/pm',errors='replace').read(); num=lambda p:float((re.search(p,pm) or [0,'nan'])[1])
kt=re.search(r'^kernel_task\s+0\s+([\d.]+)\s+[\d.]+\s+[\d.]+\s+[\d.]+\s+([\d.]+)',pm,re.M); ws=re.search(r'^WindowServer\s+\d+\s+([\d.]+)',pm,re.M)
tmr=sum(float(x) for x in re.findall(r'Vector 0xdd\(TMR\): ([\d.]+)',pm))
sp=open(T+'/spin',errors='replace').read() if os.path.exists(T+'/spin') else ''
def thread(n):
    m=re.search(r'Thread name "'+n+r'".*?cpu time ([\d.]+)(s|ms)?',sp); d=re.search(r'^Duration:\s+([\d.]+)s',sp,re.M)
    return float(m[1])*(.001 if m[2]=='ms' else 1)/float(d[1])*100 if m and d else 0.0
fps=rate('debug.nvrmfb_dblbuf_frames')
row={'time':time.strftime('%F %T'),'label':label,'scanout_ce':b.get('debug.nvaccel_scanout_ce',-1),'quiet':b.get('debug.nvrmfb_dblbuf_quiet',-1),
 'frames_s':round(fps,1),'gpu_W':round(av('power_w'),1),'gpu_MHz':round(av('gpc_mhz')),'mem_MHz':round(av('dram_mhz')),'gpu_busy_pct':round(av('gr_pct'),1),
 'P0_pct':round(100*sum(r['pstate']=='0' for r in g)/max(len(g),1)),'cpu_W':num(r'package power[^:]*: ([\d.]+)W'),
 'copy_thread_pct_core':round(thread('NVDisplayPipe'),1),'kernel_task_pct_core':round(float(kt[1])/10,1) if kt else 0,'windowserver_pct_core':round(float(ws[1])/10,1) if ws else 0,
 'timer_irq_s':round(tmr),'copy_ms':round((b.get('debug.nvaccel_scanout_ce_us_avg',0) if b.get('debug.nvaccel_scanout_ce',0)>0 else b.get('debug.nvrmfb_dblbuf_copy_us_avg',0))/1000,2),
 'ce_frames_s':round(rate('debug.nvaccel_scanout_ce_frames'),1),'ce_fails':b.get('debug.nvaccel_scanout_ce_fails',0)}
new=not os.path.exists(out)
with open(out,'a') as f:
    w=csv.DictWriter(f,row); new and w.writeheader(); w.writerow(row)
for k,v in row.items(): print(f'{k:24s}{v}')
P
rm -rf "$T"
