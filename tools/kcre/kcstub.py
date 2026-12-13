import struct,sys,bisect,re
exec(open('kcdis.py').read().split("if __name__")[0])
bs=[]
for l in open('bkc.syms'):
    p=l.split()
    if len(p)==3 and re.fullmatch(r"[0-9a-f]{16}",p[0]): bs.append((int(p[0],16),p[2]))
ba=[a for a,_ in bs]
def bsym(a):
    i=bisect.bisect_right(ba,a)-1; b,n=bs[i]; return n+('' if a==b else '+0x%x'%(a-b))
for s in sys.argv[1:]:
    va=int(s,16); f.seek(v2o(va)); code=f.read(6)
    assert code[:2]==b'\xff\x25',code.hex()
    got=va+6+struct.unpack('<i',code[2:])[0]
    f.seek(v2o(got)); raw=struct.unpack('<Q',f.read(8))[0]
    # kernel collection chained fixup DYLD_CHAINED_PTR_X86_64_KERNEL_CACHE: target:30, cacheLevel:2 ...
    tgt=raw&0x3fffffff; lvl=(raw>>30)&3
    print(s,'got %x raw %016x lvl %d tgt %x'%(got,raw,lvl,tgt), bsym(tgt+0xffffff8000100000) if lvl==0 else sym(tgt))
