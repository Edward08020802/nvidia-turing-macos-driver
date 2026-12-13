#!/usr/bin/env python3
"""framestats.py <heaven-bench output dir>: frame-time statistics from frames.csv plus the monitors' averages.
Stutter measures: p95/p99/max frame time, frames over 2x and 4x the median ("hitches"), and the share of time spent in
frames longer than 33 ms (what a player feels as stutter)."""
import csv, os, re, statistics, sys

d = sys.argv[1]
rows = list(csv.DictReader(open(os.path.join(d, 'frames.csv'))))
iv = [float(r['interval_ms']) for r in rows][30:]          # skip loading / first frames
sw = [float(r['swap_ms']) for r in rows][30:]
out = []
if iv:
    s = sorted(iv); n = len(s); med = s[n // 2]; tot = sum(iv)
    pc = lambda p: s[min(n - 1, int(n * p))]
    out.append(f"frames {n}  avg fps {1000 * n / tot:.1f}  median {med:.2f} ms ({1000 / med:.1f} fps)")
    out.append(f"frame ms p90 {pc(.90):.1f}  p95 {pc(.95):.1f}  p99 {pc(.99):.1f}  p99.9 {pc(.999):.1f}  max {s[-1]:.1f}")
    out.append(f"hitches >2x median {sum(x > 2 * med for x in iv)}  >4x {sum(x > 4 * med for x in iv)}  "
               f">50 ms {sum(x > 50 for x in iv)}  >100 ms {sum(x > 100 for x in iv)}")
    out.append(f"time in frames >33 ms: {100 * sum(x for x in iv if x > 33.4) / tot:.1f} %   "
               f"swap blocked avg {statistics.mean(sw):.2f} ms  p99 {sorted(sw)[int(len(sw) * .99)]:.1f} ms")
else:
    out.append("no frames logged")
try:
    m = list(csv.DictReader(open(os.path.join(d, 'gpumon.csv'))))
    m = [r for r in m if r.get('heaven') == '1']
    f = lambda k: statistics.mean(float(r[k]) for r in m if r.get(k)) if any(r.get(k) for r in m) else float('nan')
    out.append(f"T2000 busy avg {f('nv_busy'):.0f} %  temp {f('nv_temp'):.0f} C   Intel busy {f('intel_busy'):.0f} %   CPU temp {f('cpu_temp'):.0f} C")
except Exception as e:
    out.append(f"gpumon: {e}")
try:
    p = [r['pstate'] for r in csv.DictReader(open(os.path.join(d, 'nvperf.csv')))]
    out.append("pstates " + "  ".join(f"P{k}:{p.count(k)}" for k in sorted(set(p))))
except Exception as e:
    out.append(f"nvperf: {e}")
try:
    t = open(os.path.join(d, 'power.txt'), errors='replace').read()
    fr = [float(x) for x in re.findall(r'System Average frequency as fraction of nominal: ([\d.]+)%', t)]
    pw = [float(x) for x in re.findall(r'Intel energy model derived package power \(CPUs\+GT\+SA\): ([\d.]+)W', t)]
    th = re.findall(r'Current pressure level: (\w+)', t)
    if fr: out.append(f"CPU freq avg {statistics.mean(fr):.0f} % of nominal (min {min(fr):.0f})" + (f"  package {statistics.mean(pw):.1f} W" if pw else ""))
    if th: out.append("thermal pressure " + ", ".join(f"{k}:{th.count(k)}" for k in sorted(set(th))))
except Exception as e:
    out.append(f"power: {e}")
try:
    e = open(os.path.join(d, 'engine.txt'), errors='replace').read()
    for k in re.findall(r'(?:FPS|Score|Min FPS|Max FPS)[: ]+[\d.]+', e)[-4:]: out.append("heaven: " + k)
except Exception:
    pass
print("\n".join(out))
