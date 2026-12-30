#!/usr/bin/env python3
# inclusive.py <sample file> [thread/queue name part] [top N]: inclusive time per function in one thread or queue of a `sample` report, as % of its samples
import re,sys,collections
f=open(sys.argv[1],errors='replace').read().splitlines(); want=sys.argv[2] if len(sys.argv)>2 else 'OpenGLMT'; top=int(sys.argv[3]) if len(sys.argv)>3 else 45
inc=collections.Counter(); slf=collections.Counter(); on=False; total=0; st=[]
def close(d):
    while st and st[-1][0]>=d:
        dd,n,name,child,outer=st.pop(); slf[name]+=n-child
        if outer: inc[name]+=n
        if st: st[-1][3]+=n
for l in f:
    m=re.match(r'^    (\d+) (Thread_.*)',l)
    if m: close(0); on=want in l; total+=int(m[1]) if on else 0; continue
    if l.startswith('Total number'): close(0); break
    if not on: continue
    m=re.match(r'^    ([+!:| ]*)(\d+) (.*?)  \(in ([^)]*)\)',l)
    if not m: continue
    d=len(m[1]); close(d); name=m[3][:95]+' ['+m[4][:22]+']'; st.append([d,int(m[2]),name,0,all(s[2]!=name for s in st)])
close(0)
print('%s: %d samples'%(want,total)); print(' incl%  self%')
for k,v in inc.most_common(top): print('%6.1f %6.1f  %s'%(100*v/total,100*slf[k]/total,k))
