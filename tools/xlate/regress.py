#!/usr/bin/env python3
"""regress.py <stock dylib> <new dylib> <out dir> <file.ll | @list.txt>... : translate every stage of every module with both
translators (build/xlate/xlrun) and compare. Reports modules whose result differs: OK vs REFUSED either way, or
different SPIR-V bytes. A module that both refuse with the same message counts as the same."""
import concurrent.futures as cf, os, re, subprocess, sys

XLRUN = os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../build/xlate/xlrun')
stock, new, out = sys.argv[1], sys.argv[2], sys.argv[3]
files = []
for a in sys.argv[4:]:   # @list.txt = one path per line (a whole AIR cache is too long for argv)
    files += [l.strip() for l in open(a[1:]) if l.strip()] if a.startswith('@') else [a]

def stages(path):
    s = open(path, errors='replace').read()
    return [st for st, key in (('vertex', '!air.vertex'), ('fragment', '!air.fragment'), ('kernel', '!air.kernel'))
            if re.search('^' + re.escape(key) + r' = ', s, re.M)]

def run(lib, tag, path, st):
    d = os.path.join(out, tag, st); os.makedirs(d, exist_ok=True)
    try:
        r = subprocess.run([XLRUN, lib, st, '-o', d, path], capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        return ('TIMEOUT', None)
    line = (r.stdout.strip().splitlines() or ['?'])[0]
    if line.startswith('OK'):
        spv = os.path.join(d, os.path.basename(path) + '.spv')
        return ('OK', open(spv, 'rb').read() if os.path.exists(spv) else None)
    return ('REFUSED', line.split('  ', 1)[-1][:200])

def one(job):
    path, st = job
    a, b = run(stock, 'stock', path, st), run(new, 'new', path, st)
    return path, st, a, b

jobs = [(f, st) for f in files for st in stages(f)]
same = diff = 0; fixed = []; broke = []; changed = []; both_refused = 0
with cf.ThreadPoolExecutor(max_workers=6) as ex:
    for path, st, a, b in ex.map(one, jobs):
        if a == b:
            same += 1
            both_refused += a[0] != 'OK'
        elif a[0] != 'OK' and b[0] == 'OK':
            fixed.append((path, st, a[1]))
        elif a[0] == 'OK' and b[0] != 'OK':
            broke.append((path, st, b[1]))
        else:
            changed.append((path, st, a[0], b[0]))
print(f"{len(files)} modules, {len(jobs)} stage translations: {same} identical ({both_refused} refused by both), "
      f"{len(fixed)} newly translate, {len(broke)} NEWLY REFUSED, {len(changed)} different output")
for p, st, why in fixed: print(f"  fixed    {st:8} {os.path.basename(p)}  (stock: {why})")
for p, st, why in broke: print(f"  BROKE    {st:8} {os.path.basename(p)}  ({why})")
for p, st, x, y in changed: print(f"  CHANGED  {st:8} {os.path.basename(p)}  stock {x} new {y}")
sys.exit(1 if broke or changed else 0)
