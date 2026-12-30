#!/usr/bin/env python3
# cmp.py <intel.txt> <nvidia.txt> [-v]: stagein's cases that differ between two runs
import re,sys
def rd(f):
    d={}; last=None
    for l in open(f,errors='replace'):
        m=re.match(r'(\d+) (.*?): (NO RESULT|[0-9a-f]{16})(.*)',l)
        if m: last=int(m[1]); d[last]=[m[2],m[3],m[4].strip(),'']
        elif last and l.startswith('   sizes'): d[last][3]=l.strip()
    return d
a,b=rd(sys.argv[1]),rd(sys.argv[2]); same=0; bad=[]
for f in sys.argv[1:3]:
    if 'DONE' not in open(f,errors='replace').read(): bad.append((0,None,None)); print('NOT FINISHED:',f)
for k in sorted(set(a)|set(b)):
    x,y=a.get(k),b.get(k)
    if x and y and x[1]==y[1]!='NO RESULT' and x[3]==y[3]: same+=1
    else: bad.append((k,x,y))
print('%d cases the same, %d different'%(same,len(bad)))
for k,x,y in [b for b in bad if b[0]][:None if '-v' in sys.argv else 14]: print('  %3d %-52s intel %s %s | nvidia %s %s'%(k,(x or y)[0],*( (x[1][:9],x[2][:44]+x[3]) if x else ('-','')),*((y[1][:9],y[2][:44]+y[3]) if y else ('-',''))))
sys.exit(bool(bad))
