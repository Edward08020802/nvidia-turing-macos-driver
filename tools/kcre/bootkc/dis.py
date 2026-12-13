import struct,sys,re,subprocess,bisect
import os; sys.argv=[sys.argv[0],os.environ.get('KX','com.apple.driver.AppleACPIPlatform')]+sys.argv[1:]
exec(open(__import__('os').path.join(__import__('os').path.dirname(__import__('os').path.abspath(sys.argv[0])),'kx2.py')).read().split("\nif __name__")[0])
ss=sorted((v,n) for v,n,t,s in syms if v)
addrs=[a for a,_ in ss]
def sym(a):
    i=bisect.bisect_right(addrs,a)-1
    if i<0: return hex(a)
    b,n=ss[i]
    return n+('' if a==b else '+0x%x'%(a-b))
def cstr(va):
    o=v2o(va)
    if o is None: return None
    s=data[o:o+80].split(b'\0')[0]
    return s.decode('latin1') if len(s)>2 and all(32<=c<127 for c in s) else None
def got(va):
    o=v2o(va)
    if o is None: return None
    raw=struct.unpack_from('<Q',data,o)[0]
    tgt=(raw&0x3fffffff)+0xffffff8000200000  # kernel-cache chained ptr: offset from KC base
    return tgt
# kernel symbols
kva,kfo=ents['com.apple.kernel']
def ksyms():
    m,c,s,ft,nc,szc,fl,_=struct.unpack_from('<IiiIIIII',data,kfo); off=kfo+32; out=[]
    for i in range(nc):
        cmd,sz=struct.unpack_from('<II',data,off)
        if cmd==2:
            symoff,nsyms,stroff,strsize=struct.unpack_from('<IIII',data,off+8)
            for j in range(nsyms):
                strx,typ,sect,desc,val=struct.unpack_from('<IBBHQ',data,symoff+16*j)
                if typ&0xe0 or not val: continue
                out.append((val,data[stroff+strx:stroff+strx+120].split(b'\0')[0].decode('latin1')))
        off+=sz
    return sorted(out)
ks=ksyms(); ka=[a for a,_ in ks]
def ksym(a):
    i=bisect.bisect_right(ka,a)-1
    if i<0: return hex(a)
    b,n=ks[i]; return n+('' if a==b else '+0x%x'%(a-b))
def dis(name_or_addr,length=None):
    if name_or_addr.startswith('0x'): start=int(name_or_addr,16)
    else: start=[v for v,n in ss if name_or_addr in n][0]
    i=bisect.bisect_right(addrs,start); end=start+length if length else addrs[i]
    blob=data[v2o(start):v2o(start)+(end-start)]
    open('blob.bin','wb').write(blob)
    open('blob.s','w').write('.text\n.incbin "blob.bin"\n')
    subprocess.check_call(['clang','-c','-arch','x86_64','blob.s','-o','blob.o'])
    t=subprocess.check_output(['xcrun','llvm-objdump','-d','--no-show-raw-insn','--x86-asm-syntax=intel','blob.o']).decode()
    lines=[]
    for l in t.splitlines():
        m=re.match(r'\s*([0-9a-f]+):\s+(.*)',l)
        if m: lines.append((int(m.group(1),16)+start,m.group(2)))
    print('==== %s  %#x..%#x'%(sym(start),start,end))
    for k,(a,ins) in enumerate(lines):
        nxt=lines[k+1][0] if k+1<len(lines) else end
        extra=''
        ins=re.sub(r'\s*<[^>]*>','',ins)
        if re.match(r'inc\s+qword ptr \[rip',ins): continue
        j=re.match(r'(call|j\w+)\s+0x([0-9a-f]+)$',ins)
        if j:
            tgt=(int(j.group(2),16)+start)&0xffffffffffffffff
            extra=' -> '+(sym(tgt) if ksegs[0][1]<=tgt<ksegs[0][1]+ksegs[0][2] else 'K:'+ksym(tgt))
            ins='%s %#x'%(j.group(1),tgt)
        mm=re.search(r'\[rip ([+-]) 0x([0-9a-f]+)\]',ins)
        if mm:
            tgt=nxt+(int(mm.group(2),16) if mm.group(1)=='+' else -int(mm.group(2),16))
            s=cstr(tgt)
            if s: extra=' ; "%s"'%s[:70]
            elif ins.startswith(('call','jmp')) or 'qword ptr' in ins:
                g=got(tgt)
                extra=' ; [%#x] %s'%(tgt, (ksym(g) if g else '') if (tgt>=0xffffff80014e9000 and tgt<0xffffff80014e9218) else sym(tgt))
            else: extra=' ; %#x %s'%(tgt,sym(tgt))
        print('%x  %s%s'%(a,ins,extra))
if __name__=='__main__':
    for a in sys.argv[2:]:
        if ':' in a: n,l=a.split(':'); dis(n,int(l,0))
        else: dis(a)
