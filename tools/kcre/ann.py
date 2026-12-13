# Annotate llvm-objdump output of a chunk at base argv[2] (from KC argv[3]) with absolute addresses,
# branch targets and the cstrings that rip-relative operands point at. Drops profiling counter increments.
import re, sys
txt, base, kcpath = sys.argv[1], int(sys.argv[2], 16), sys.argv[3]
kc = open(kcpath, 'rb')
def cstr(addr):
    try:
        kc.seek(addr); s = kc.read(90).split(b'\0')[0]
    except (OSError, ValueError, OverflowError):
        return None
    return s.decode('latin1') if len(s) > 3 and all(32 <= c < 127 for c in s) else None
for line in open(txt):
    m = re.match(r'\s*([0-9a-f]+):\s*(.*)', line.rstrip())
    if not m: continue
    ins = m.group(2)
    if re.match(r'inc\s+qword ptr \[rip', ins): continue
    addr = base + int(m.group(1), 16); extra = ''
    t = re.search(r'## (0x[0-9a-f]+)', ins)
    if t:
        tgt = (int(t.group(1), 16) + base) & (2**64 - 1); s = cstr(tgt) if tgt < 2**40 else None
        extra = f'   ; {tgt:#x}' + (f' "{s[:70]}"' if s else '')
        ins = ins.split('##')[0].rstrip()
    j = re.search(r'\b(call|j[a-z]+)\s+(0x[0-9a-f]+)', ins)
    if j: extra += f'   -> {((int(j.group(2), 16) + base) & (2**64 - 1)):#x}'
    ins = re.sub(r'\s*<__text\+0x[0-9a-f]+>', '', ins)
    print(f'{addr:#x}  {ins}{extra}')
