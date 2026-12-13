import struct,sys,re
exec(open(__import__('os').path.join(__import__('os').path.dirname(__import__('os').path.abspath(sys.argv[0])),'kcx.py')).read().split("\nif __name__")[0])
name=sys.argv[1]
va0,fo0=ents[name]
magic,cpu,sub,ft,ncmds,szcmds,flags,_=struct.unpack_from('<IiiIIIII',data,fo0)
off=fo0+32; ksegs=[]; sects=[]; symtab=None
for i in range(ncmds):
    cmd,sz=struct.unpack_from('<II',data,off)
    if cmd==0x19:
        n=data[off+8:off+24].rstrip(b'\0').decode(); va,vs,fo,fs,mp,ip,ns,fl=struct.unpack_from('<QQQQiiII',data,off+24)
        ksegs.append((n,va,vs,fo,fs))
        so=off+72
        for j in range(ns):
            sn=data[so:so+16].rstrip(b'\0').decode(); sg=data[so+16:so+32].rstrip(b'\0').decode()
            sa,ss,sfo=struct.unpack_from('<QQI',data,so+32)
            sects.append((sg,sn,sa,ss,sfo)); so+=80
    if cmd==2:
        symtab=struct.unpack_from('<IIII',data,off+8)
    off+=sz
def v2o(va):
    for n,a,s,o,fs in ksegs:
        if a<=va<a+s: return o+(va-a)
    for n,a,s,o,fs in segs:
        if a<=va<a+s: return o+(va-a)
    return None
syms=[]
if symtab:
    symoff,nsyms,stroff,strsize=symtab
    for i in range(nsyms):
        strx,typ,sect,desc,val=struct.unpack_from('<IBBHQ',data,symoff+16*i)
        if typ&0xe0: continue
        nm=data[stroff+strx:stroff+strx+200].split(b'\0')[0].decode('latin1')
        syms.append((val,nm,typ,sect))
if __name__=='__main__':
    print('segs',[(n,hex(a),hex(s),hex(o)) for n,a,s,o,fs in ksegs])
    print('sects',[(g,n,hex(a),hex(s)) for g,n,a,s,o in sects])
    print('symtab',symtab,len(syms))
    pat=re.compile(sys.argv[2],re.I) if len(sys.argv)>2 else None
    for v,n,t,s in sorted(syms):
        if pat and pat.search(n) and v: print(hex(v),n)
