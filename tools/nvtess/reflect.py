#!/usr/bin/env python3
# reflect.py <shader_cache folder> <out folder>: one text file per shader program of Transport Fever 2 (its saved SPIR-V), with what a
# pipeline needs: descriptor bindings, push constant size, vertex inputs, colour outputs, patch size. Read by vkpipes.c.
import struct,sys,glob,os,collections
src,out=sys.argv[1:3]; os.makedirs(out,exist_ok=True)
STAGE={'vert':1,'tesc':2,'tese':4,'frag':16}
def parse(path):
    b=open(path,'rb').read(); w=struct.unpack('<%dI'%(len(b)//4),b); i=5
    dec=collections.defaultdict(dict); mdec=collections.defaultdict(dict); T={}; C={}; V=[]; modes=[]; spec=[]
    while i<len(w):
        n,op=w[i]>>16,w[i]&0xffff; a=w[i+1:i+n]
        if op==71: dec[a[0]][a[1]]=a[2] if len(a)>2 else 1
        elif op==72: mdec[a[0]].setdefault(a[1],{})[a[2]]=a[3] if len(a)>3 else 1
        elif op in(19,20,21,22,23,24,25,26,27,28,29,30,32): T[a[0]]=(op,)+tuple(a[1:])
        elif op==43: C[a[1]]=a[2]
        elif op==59: V.append((a[0],a[1],a[2]))
        elif op==16: modes.append(tuple(a[1:]))
        i+=n
    return dec,mdec,T,C,V,modes
def size(T,C,dec,mdec,t):
    k=T[t]
    if k[0] in(21,22): return k[1]//8
    if k[0]==23: return k[2]*size(T,C,dec,mdec,k[1])
    if k[0]==24: return k[2]*16
    if k[0]==28: return C[k[2]]*dec[t].get(6,16)
    if k[0]==30:
        return max([mdec[t].get(m,{}).get(35,0)+size(T,C,dec,mdec,x) for m,x in enumerate(k[1:])] or [0])
    return 0
progs=collections.defaultdict(dict)
for f in sorted(glob.glob(src+'/*.spv'),key=os.path.getmtime):
    name,h,st=os.path.basename(f)[:-4].rsplit('_',2); progs[name][st]=f
done=0
for name,p in progs.items():
    if 'vert' not in p or 'frag' not in p: continue
    binds={}; push=0; vin=[]; outs=set(); patch=0
    for st,f in p.items():
        dec,mdec,T,C,V,modes=parse(f)
        for ptr,var,sc in V:
            t=T[ptr][2]; d=dec[var]; cnt=1
            while T[t][0]==28 and sc in(0,2,12): cnt*=C[T[t][2]]; t=T[t][1]
            if 33 in d:
                if T[t][0]==27: ty=1
                elif T[t][0]==26: ty=0
                elif T[t][0]==25: ty=(4 if T[t][6]==1 else 5) if T[t][2]==5 else (2 if T[t][6]==1 else 3)
                elif T[t][0]==30: ty=7 if sc==12 or 3 in dec[t] else 6
                else: ty=6
                key=(d.get(34,0),d[33]); o=binds.get(key,(ty,cnt,0)); binds[key]=(ty,cnt,o[2]|STAGE[st])
            if sc==9: push=max(push,size(T,C,dec,mdec,t))
            if st=='vert' and sc==1 and 30 in d and 11 not in d:
                n=T[t]; many=1
                while n[0]==28: many*=C[n[2]]; n=T[n[1]]     # an array takes one location per element
                cols,base=(n[2],T[n[1]]) if n[0]==24 else (1,n)
                comp,cn=(T[base[1]],base[2]) if base[0]==23 else (base,1)
                cls='f' if comp[0]==22 else ('i' if comp[2] else 'u')
                for c in range(cols*many): vin.append((d[30]+c,cls,cn))
            if st=='frag' and sc==3 and 30 in d and 11 not in d:
                n=T[t]; comp=T[n[1]] if n[0]==23 else n; outs.add((d[30],'f' if comp[0]==22 else ('i' if comp[2] else 'u')))
        for m in modes:
            if m[0]==26 and st=='tesc': patch=m[1]
    with open(os.path.join(out,name+'.txt'),'w') as o:
        for st in('vert','tesc','tese','frag'):
            if st in p: o.write('stage %d %s\n'%(STAGE[st],p[st]))
        for (s,b),(ty,cnt,fl) in sorted(binds.items()): o.write('bind %d %d %d %d %d\n'%(s,b,ty,cnt,fl))
        o.write('push %d\npatch %d\n'%((push+3)//4*4,patch))
        for l,c,n in sorted(set(vin)): o.write('in %d %s %d\n'%(l,c,n))
        for l,c in sorted(outs): o.write('out %d %s\n'%(l,c))
    done+=1
print(done,'programs')
