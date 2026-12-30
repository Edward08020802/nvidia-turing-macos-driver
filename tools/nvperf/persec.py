#!/usr/bin/env python3
# persec.py <frame log csv>...: frames per second for each second after the level is up (first second with 30+ frames), and the longest frame in it
import csv,sys
for f in sys.argv[1:]:
    r=[x for x in csv.DictReader(open(f)) if x.get('swap_ms')]; t0=float(r[0]['t_ms']); b={}
    for x in r: b.setdefault(int((float(x['t_ms'])-t0)/1000),[]).append(float(x['interval_ms']))
    s=next(k for k in sorted(b) if len(b[k])>30 and len(b.get(k+1,[]))>30)+1
    print(f.split('/')[-1][:-4].ljust(18),' '.join('%d/%.0f'%(len(b[k]),max(b[k])) for k in sorted(b) if k>=s))
