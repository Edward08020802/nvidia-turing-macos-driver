import struct,sys
KC='/System/Library/KernelCollections/BootKernelExtensions.kc'
f=open(KC,'rb'); data=f.read()
magic,cpu,sub,ft,ncmds,szcmds,flags,_=struct.unpack_from('<IiiIIIII',data,0)
off=32; ents={}; segs=[]
for i in range(ncmds):
    cmd,sz=struct.unpack_from('<II',data,off)
    if cmd==0x80000035:
        vmaddr,fileoff,stroff,_r=struct.unpack_from('<QQII',data,off+8)
        name=data[off+stroff:off+sz].split(b'\0')[0].decode()
        ents[name]=(vmaddr,fileoff)
    if cmd==0x19:
        name=data[off+8:off+24].rstrip(b'\0').decode(); va,vs,fo,fs=struct.unpack_from('<QQQQ',data,off+24); segs.append((name,va,vs,fo,fs))
    off+=sz
if __name__=='__main__':
    want=sys.argv[1]
    for n,(va,fo) in ents.items():
        if want in n: print(n,hex(va),hex(fo))
    print([ (n,hex(a),hex(s),hex(o)) for n,a,s,o,fs in segs][:8])
