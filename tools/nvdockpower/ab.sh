#!/bin/bash
# ab.sh [rounds=3] [seconds per phase=10]: switch the dock fix off/on in turns with the same thing on screen and compare; the first 3 s of a
# phase are left out. Fairer than two measure.sh runs (GPU clocks and background work drift). Leaves the fix ON. Appends to build/nvdockpower/ab.csv.
D=$(cd "$(dirname "$0")/../.." && pwd); N=${1:-3}; P=${2:-10}; T=$(mktemp -d)
trap 'sudo -n sysctl -w debug.nvrmfb_dblbuf_quiet=1 debug.nvaccel_scanout_ce=1 >/dev/null; kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
"$D/build/nvperf/nvperf" -c -i 1000 -n $((2*N*P+4)) > "$T/gpu" 2>/dev/null &
sudo -n powermetrics --samplers cpu_power -i 1000 -n $((2*N*P+4)) 2>/dev/null | awk '/^\*\*\* Sampled/{t=$0} /package power/{match($0,/: [0-9.]+W/); split(t,a,"("); print a[2]"|"substr($0,RSTART+2,RLENGTH-3); fflush()}' > "$T/cpu" &
now() { python3 -c 'import time;print(time.time())'; }
snap() { echo "$1 $2 $(now) $(top -l 1 -pid 0 -stats time 2>/dev/null | tail -1 | tr -d ' ') $(ps -o time= -p "$(pgrep -x WindowServer)" | tr -d ' ') $(sysctl -n debug.nvrmfb_dblbuf_frames debug.nvaccel_scanout_ce_frames debug.nvaccel_scanout_ce_fails | tr '\n' ' ')" >> "$T/ph"; }
sleep 1
for r in $(seq "$N"); do for v in 0 1; do
  sudo -n sysctl -w debug.nvrmfb_dblbuf_quiet=$v debug.nvaccel_scanout_ce=$v >/dev/null; sleep 3; snap $v a; sleep $((P-3)); snap $v b
done; done
wait
cp "$T"/* "$D/build/nvdockpower/ab-last/" 2>/dev/null
python3 - "$T" "$D/build/nvdockpower/ab.csv" <<'P'
import csv,sys,time,os,re,statistics as st
T,out=sys.argv[1:]
def sec(s):
    p=[float(x) for x in s.replace('-',':').split(':')]; v=0
    for x in p: v=v*60+x
    return v
ph=[l.split() for l in open(T+'/ph')]; day=time.strftime('%Y-%m-%d ')
gpu=[(time.mktime(time.strptime(day+r['time'],'%Y-%m-%d %H:%M:%S')),r) for r in csv.DictReader(open(T+'/gpu'))]
cpu=[]
for l in open(T+'/cpu'):
    m=re.search(r'(\d\d:\d\d:\d\d).*\|([\d.]+)',l) or None
    if m: cpu.append((time.mktime(time.strptime(day+m[1],'%Y-%m-%d %H:%M:%S')),float(m[2])))
res={'0':[],'1':[]}
for a,b in zip(ph[::2],ph[1::2]):
    t0,t1=float(a[2]),float(b[2]); dt=t1-t0; g=[r for t,r in gpu if t0+1<=t<=t1]; c=[w for t,w in cpu if t0+1<=t<=t1]
    m=lambda k:st.mean(float(r[k]) for r in g) if g else float('nan')
    res[a[0]].append(dict(frames_s=(int(b[5])-int(a[5]))/dt,ce_s=(int(b[6])-int(a[6]))/dt,gpu_W=m('power_w'),gpu_MHz=m('gpc_mhz'),mem_MHz=m('dram_mhz'),gpu_busy=m('gr_pct'),cpu_W=st.mean(c) if c else float('nan'),
      kernel_task_pct=(sec(b[3])-sec(a[3]))/dt*100,windowserver_pct=(sec(b[4])-sec(a[4]))/dt*100,fails=int(b[7])))
new=not os.path.exists(out)
with open(out,'a') as f:
    if new: f.write('time,fix,'+','.join(res['0'][0])+'\n')
    for v in '01':
        for r in res[v]: f.write(time.strftime('%F %T')+f',{v},'+','.join(f'{x:.2f}' for x in r.values())+'\n')
print(f'{"":18s}{"off":>9s}{"on":>9s}   each phase off | on')
for k in res['0'][0]:
    o=[r[k] for r in res['0']]; n=[r[k] for r in res['1']]
    print(f'{k:18s}{st.mean(o):9.2f}{st.mean(n):9.2f}   '+' '.join(f'{x:.1f}' for x in o)+' | '+' '.join(f'{x:.1f}' for x in n))
P
