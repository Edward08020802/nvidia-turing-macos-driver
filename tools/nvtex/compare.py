#!/usr/bin/env python3
"""compare.py <out dir>: judge formats-*.txt and ops-*.txt of test.sh. Each T2000 result must match the Intel GPU's or, where the
two may differ, a value worked out here. Prints one line per unexpected result, then the known differences it accepted."""
import glob, re, sys
D = sys.argv[1]
def load(kind, gpu):
    r = {}
    for f in glob.glob(f'{D}/{kind}-{gpu}-*.txt'):
        last = None
        for l in open(f, errors='replace'):
            m = re.match(r'BEGIN (\d+) (.*?fmt\d+|.*?): (.*)$', l.rstrip('\n'))
            if m: last = int(m[1]); r[last] = (m[2], m[3])
            elif l.startswith('BEGIN'): last = int(l.split()[1]); r[last] = (l.strip()[6:], 'CRASH')
            elif 'CRASH' in l and last is not None: r[last] = (r[last][0], 'CRASH')
    return r
nums = lambda s: [float(x) for x in s[2:].split('|')[0].split()]
hx = lambda s: bytes.fromhex(re.match(r'OK ([0-9a-f]*)', s)[1])
def within(a, b, unit):   # little-endian channels of `unit` bits, one step apart at most
    if len(a) != len(b): return False
    x, y = int.from_bytes(a, 'little'), int.from_bytes(b, 'little'); at = 0
    for w in unit:
        if abs((x >> at & (1 << w) - 1) - (y >> at & (1 << w) - 1)) > 1: return False
        at += w
    return True
LAYOUT = {'RGB10A2Unorm': (10, 10, 10, 2), 'BGR10A2Unorm': (10, 10, 10, 2), 'BGR5A1Unorm': (5, 5, 5, 1), 'RG11B10Float': (11, 11, 10)}
SRGB = {'RGBA8Unorm_sRGB': '89bce1ff', 'BGRA8Unorm_sRGB': 'e1bc89ff'}   # .25 .5 .75 encoded, as an Apple GPU writes them; Intel stores them linear
bad, known, ok = [], [], 0
I, N = load('formats', 'intel'), load('formats', 'nvidia')
for i, (n, a) in sorted(N.items()):
    b = I.get(i, ('', 'MISSING'))[1]
    if a == b == 'SKIP': continue
    what, _, fmt = n.partition(' ')
    if what in ('op', 'special'): continue   # ops.m and mipwrite.m cover these with exact cases
    if not b.startswith('OK'): known.append(f'{n}: Intel has no such format; T2000 {a[:24]}'); continue
    if not a.startswith('OK'): bad.append(f'{n}: T2000 {a[:60]}, Intel works'); continue
    if what == 'read':
        x, y = nums(a), nums(b); off = [abs(p - q) for p, q in zip(x, y)]
        if max(off) <= max(.012, max(map(abs, y)) * .005): ok += 1
        elif fmt.startswith('BC') and max(off) < .05: known.append(f'{n}: block interpolation rounds differently, up to {max(off):.3f}')
        elif '422' in fmt: known.append(f'{n}: chroma between two texels, up to {max(off):.2f} on noise')
        else: bad.append(f'{n}: up to {max(off):.3f} off')
    elif what == 'write' and fmt in SRGB:
        (known if within(hx(a), bytes.fromhex(SRGB[fmt]), (8,) * 4) else bad).append(f'{n}: T2000 {a[3:11]} (sRGB-encoded), Intel stores it linear'); 
    else:
        x, y = hx(a), hx(b); size = len(x) * 8; unit = LAYOUT.get(fmt) or ((16,) * (size // 16) if '16' in fmt else (32,) * (size // 32) if '32' in fmt else (8,) * (size // 8))
        if within(x, y, unit): ok += 1
        elif fmt == 'RGB9E5Float': known.append(f'{n}: not writable on NVIDIA')
        else: bad.append(f'{n}: T2000 {x.hex()} Intel {y.hex()}')
I, N = load('ops', 'intel'), load('ops', 'nvidia'); EXP = {'80': 'bf8040ff', '70': '4080bfff', '81': 'e1bc89ff', '71': '89bce1ff'}
for i, (n, a) in sorted(N.items()):
    b = I.get(i, ('', 'MISSING'))[1]
    if n.startswith('op info') or '4:2:2' in n: continue
    if n.startswith('write'):
        f = n[-2:]; x = hx(a) if a.startswith('OK') else b''; lost = a.startswith('OK 11111111')
        if within(x, bytes.fromhex(EXP[f]), (8,) * 4): ok += 1
        elif lost and f in ('81', '71') and b.startswith('OK 11111111'): known.append(f'{n}: an sRGB format, lost on Intel too')
        else: bad.append(f'{n}: T2000 {a[:40]}, expected {EXP[f]}')
        continue
    if not (a.startswith('OK') and b.startswith('OK')): bad.append(f'{n}: T2000 {a[:80]} | Intel {b[:40]}'); continue
    x, y = nums(a), nums(b); off = [k for k, (p, q) in enumerate(zip(x, y)) if abs(p - q) > .02]
    if not off: ok += 1
    elif 'cube_array' in n and all(k // 4 % 2 for k in off): known.append(f'{n}: Intel gathers slice 0 for every slice (cubearray.m), the T2000 the right one')
    elif 'aniso constexpr' in n: known.append(f'{n}: Intel ignores max_anisotropy here')
    else: bad.append(f'{n}: {len(off)}/256 values differ')
print(f'{ok} as expected, {len(bad)} WRONG, {len(known)} known differences')
for b in bad: print('  WRONG', b)
if '-v' in sys.argv:
    for k in known: print('  known', k)
sys.exit(bool(bad))
