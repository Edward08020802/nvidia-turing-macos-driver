import struct,sys,subprocess,bisect,re,os
KC='/System/Library/KernelCollections/SystemKernelExtensions.kc'
f=open(KC,'rb')
hdr=f.read(32); magic,cpu,sub,ft,ncmds,szcmds,flags,_=struct.unpack('<IiiIIIII',hdr)
cmds=f.read(szcmds); segs=[]; off=0
for i in range(ncmds):
    cmd,sz=struct.unpack_from('<II',cmds,off)
    if cmd==0x19:
        name=cmds[off+8:off+24].rstrip(b'\0').decode(); vmaddr,vmsize,fileoff,filesize=struct.unpack_from('<QQQQ',cmds,off+24)
        segs.append((name,vmaddr,vmsize,fileoff,filesize))
    off+=sz
def v2o(va):
    for n,a,s,o,fs in segs:
        if a<=va<a+s: return o+(va-a)
    raise SystemExit('no seg for %x'%va)
syms=[]
for l in open('kc.syms'):
    p=l.split()
    if len(p)==3 and re.fullmatch(r"[0-9a-f]{16}",p[0]):
        syms.append((int(p[0],16),p[2]))
addrs=[a for a,_ in syms]
def sym(a):
    i=bisect.bisect_right(addrs,a)-1
    if i<0: return hex(a)
    b,n=syms[i]
    return n+('' if a==b else '+0x%x'%(a-b))
def dis(start,end,out):
    f.seek(v2o(start)); data=f.read(end-start)
    open('blob.s','w').write('.text\n.globl _b\n_b:\n'+''.join('.byte %s\n'%','.join(str(x) for x in data[i:i+32]) for i in range(0,len(data),32)))
    subprocess.check_call(['clang','-c','-arch','x86_64','blob.s','-o','blob.o'])
    t=subprocess.check_output(['otool','-tvj','blob.o']).decode() if False else subprocess.check_output(['xcrun','llvm-objdump','-d','--no-show-raw-insn','--x86-asm-syntax=intel','blob.o']).decode()
    o=open(out,'w')
    for l in t.splitlines():
        m=re.match(r'\s*([0-9a-f]+):\s+(.*)',l)
        if not m: continue
        a=int(m.group(1),16)+start; ins=m.group(2)
        def fix(mm):
            tgt=int(mm.group(1),16)+start
            return '0x%x <%s>'%(tgt,sym(tgt))
        if re.match(r'(call|j\w+)\s+0x',ins): ins=re.sub(r'0x([0-9a-f]+)( <.*>)?$',fix,ins)
        mm=re.search(r'\[rip ([+-]) 0x([0-9a-f]+)\]',ins)
        if mm:
            # need next insn addr: approximate later
            ins+='   ;RIP'
        o.write('%x: %s\n'%(a,ins))
    o.close()
if __name__=='__main__':
    s=int(sys.argv[1],16); e=int(sys.argv[2],16); dis(s,e,sys.argv[3])
    print(segs[:12])
