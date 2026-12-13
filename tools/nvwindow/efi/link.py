#!/usr/bin/env python3
"""Minimal COFF -> PE32+ EFI linker for one self-contained x86-64 object (Xcode has clang but no lld-link).

Keeps .text/.rdata/.data/.bss, resolves IMAGE_REL_AMD64_REL32(_1.._5) and ADDR32NB, refuses anything that would
need a base relocation (ADDR64/ADDR32) or an undefined symbol. Adds a .reloc section with one no-op block so the
image is plainly relocatable (ImageBase 0, RELOCS_STRIPPED not set). Usage: link.py in.obj out.efi entry subsystem
"""
import struct, sys

obj, out, entry_name, subsystem = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
d = open(obj, 'rb').read()
machine, nsec, _, symptr, nsym, optsz, _ = struct.unpack_from('<HHIIIHH', d, 0)
assert machine == 0x8664 and optsz == 0, 'not an x86-64 COFF object'
strtab = symptr + nsym * 18

def name_of(raw):
    if raw[:4] == b'\0\0\0\0':
        off = struct.unpack_from('<I', raw, 4)[0]
        return d[strtab + off:d.index(b'\0', strtab + off)].decode()
    return raw.rstrip(b'\0').decode()

secs = []
for i in range(nsec):
    raw = d[20 + 40 * i:20 + 40 * (i + 1)]
    nm = raw[:8]
    if nm[:1] == b'/':
        off = int(nm[1:].rstrip(b'\0'))
        nm_s = d[strtab + off:d.index(b'\0', strtab + off)].decode()
    else:
        nm_s = nm.rstrip(b'\0').decode()
    _, _, size, ptr, rptr, _, nrel, _, ch = struct.unpack_from('<IIIIIIHHI', raw, 8)
    secs.append(dict(name=nm_s, size=size, ptr=ptr, rptr=rptr, nrel=nrel, ch=ch))

syms = []
i = 0
while i < nsym:
    raw = d[symptr + 18 * i:symptr + 18 * (i + 1)]
    value, secno, typ, scl, naux = struct.unpack_from('<IhHBB', raw, 8)
    syms.append(dict(name=name_of(raw[:8]), value=value, sec=secno))
    for _ in range(naux):
        syms.append(None)
    i += 1 + naux

KEEP = {'.text': 0x60000020, '.rdata': 0x40000040, '.data': 0xC0000040, '.bss': 0xC0000080}
ALIGN, FALIGN = 0x1000, 0x200
up = lambda x, a: (x + a - 1) & ~(a - 1)
rva, layout = ALIGN, {}
for idx, s in enumerate(secs):
    if s['name'] in KEEP and s['size']:
        layout[idx] = rva
        rva = up(rva + s['size'], ALIGN)
    elif s['name'] not in ('.debug$S', '.llvm_addrsig', '.drectve', '.data', '.bss') and s['size'] and not s['name'].startswith('.debug'):
        sys.exit('unexpected section %s' % s['name'])
reloc_rva = rva
size_of_image = up(reloc_rva + 12, ALIGN)

image = bytearray(size_of_image)
for idx, base in layout.items():
    s = secs[idx]
    if s['ch'] & 0x80:      # uninitialized
        continue
    image[base:base + s['size']] = d[s['ptr']:s['ptr'] + s['size']]

def sym_rva(si):
    s = syms[si]
    if s is None or s['sec'] <= 0:
        sys.exit('undefined or absolute symbol %r' % (s and s['name']))
    if s['sec'] - 1 not in layout:
        sys.exit('symbol %s in a dropped section' % s['name'])
    return layout[s['sec'] - 1] + s['value']

for idx, base in layout.items():
    s = secs[idx]
    for r in range(s['nrel']):
        va, si, typ = struct.unpack_from('<IIH', d, s['rptr'] + 10 * r)
        p = base + va
        if 4 <= typ <= 9:                       # REL32, REL32_1..REL32_5
            add = struct.unpack_from('<i', image, p)[0]
            v = sym_rva(si) + add - (p + 4 + (typ - 4))
            struct.pack_into('<i', image, p, v)
        elif typ == 3:                          # ADDR32NB (RVA)
            add = struct.unpack_from('<I', image, p)[0]
            struct.pack_into('<I', image, p, sym_rva(si) + add)
        else:
            sys.exit('relocation type %d would need a base relocation; not supported' % typ)

struct.pack_into('<IIHH', image, reloc_rva, ALIGN, 12, 0, 0)     # one block, two ABSOLUTE (padding) entries

entry = [s for s in syms if s and s['name'] == entry_name]
if not entry:
    sys.exit('no entry symbol %s' % entry_name)
entry_rva = sym_rva(syms.index(entry[0]))

out_secs = [(secs[i]['name'], layout[i], secs[i]['size'], KEEP[secs[i]['name']]) for i in sorted(layout)]
out_secs.append(('.reloc', reloc_rva, 12, 0x42000040))
hdr_size = up(0x40 + 4 + 20 + 240 + 40 * len(out_secs), FALIGN)
f = bytearray(hdr_size)
f[0:2] = b'MZ'; struct.pack_into('<I', f, 0x3C, 0x40)
f[0x40:0x44] = b'PE\0\0'
struct.pack_into('<HHIIIHH', f, 0x44, 0x8664, len(out_secs), 0, 0, 0, 240, 0x0022)
o = 0x58
code_size = sum(s[2] for s in out_secs if s[3] & 0x20)
idata_size = sum(up(s[2], FALIGN) for s in out_secs if s[3] & 0x40)
struct.pack_into('<HBBIIIII', f, o, 0x20B, 14, 0, up(code_size, FALIGN), idata_size, 0, entry_rva, ALIGN)
struct.pack_into('<QIIHHHHHHIIIIHHQQQQII', f, o + 24, 0, ALIGN, FALIGN, 0, 0, 0, 0, 0, 0, 0,
                 size_of_image, hdr_size, 0, subsystem, 0, 0x100000, 0x1000, 0x100000, 0x1000, 0, 16)
dd = o + 112
struct.pack_into('<II', f, dd + 5 * 8, reloc_rva, 12)              # base relocation directory
sh = o + 240
body = bytearray()
fptr = hdr_size
for k, (nm, srva, ssize, ch) in enumerate(out_secs):
    raw = bytes(image[srva:srva + ssize]) if not ch & 0x80 else b''
    rsize = up(len(raw), FALIGN) if raw else 0
    struct.pack_into('<8sIIIIIIHHI', f, sh + 40 * k, nm.encode(), ssize, srva, rsize, fptr if raw else 0, 0, 0, 0, 0, ch)
    body += raw + b'\0' * (rsize - len(raw))
    fptr += rsize
open(out, 'wb').write(bytes(f) + bytes(body))
print('%s: entry 0x%x, SizeOfImage 0x%x, sections %s' % (out, entry_rva, size_of_image,
      ', '.join('%s@0x%x+0x%x' % (s[0], s[1], s[2]) for s in out_secs)))
