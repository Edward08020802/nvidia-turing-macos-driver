#!/usr/bin/env python3
# power.py <seconds> : every 0.5 s: monotonic ms, CPU package W, CPU MHz (busy average), battery mA (negative = draining), adapter W. Needs passwordless sudo (powermetrics).
import subprocess,sys,time,re,plistlib
n=int(float(sys.argv[1])*2)
p=subprocess.Popen(['sudo','-n','powermetrics','-i','500','-n',str(n),'--samplers','cpu_power,thermal'],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True)
w=f=None; th=''
def batt():
    b=plistlib.loads(subprocess.run(['ioreg','-rac','AppleSmartBattery'],capture_output=True).stdout)[0]; a=b.get('Amperage',0); a-=(1<<64) if a>1<<63 else 0
    return a,b.get('AdapterDetails',{}).get('Watts'),b.get('CurrentCapacity')
for l in p.stdout:
    m=re.search(r'package .*?power.*?:\s*([\d.]+)W',l,re.I) or re.search(r'Intel energy model.*?:\s*([\d.]+)W',l)
    if m: w=float(m[1])
    m=re.search(r'System Average frequency as fraction of nominal: ([\d.]+)% \(([\d.]+) Mhz\)',l)
    if m: f=float(m[2])
    if 'pressure level' in l: th=l.split(':')[-1].strip()
    if l.startswith('*** Sampled') and w is not None: print('%.0f %.1f %.0f %d %s %s%% %s'%(time.clock_gettime(time.CLOCK_MONOTONIC_RAW)*1000,w,f or 0,*batt()[:2],batt()[2],th),flush=True)
