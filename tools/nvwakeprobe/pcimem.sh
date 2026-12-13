#!/bin/bash
# List every PCI device memory range (BAR) at or above 4 GB and flag those that lie inside RAM.
# A BAR inside RAM means some driver maps ordinary memory pages as device registers: exactly the kind of mapping
# XNU panics on when the page is later freed (pmap_recycle_page). Changes nothing, no sudo.
# Run it in a docked test-starter boot BEFORE the sleep test; saved to build/nvwakeprobe/pcimem-<time>.txt.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$ROOT/build/nvwakeprobe"
log="$ROOT/build/nvwakeprobe/pcimem-$(date +%Y%m%d-%H%M%S).txt"
ioreg -l -w0 -p IOService | python3 -I -c '
import re, subprocess, sys
ram = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout)
# RAM above 4 GB ends roughly at installed size + the hole below 4 GB (at most 4 GB): a deliberately generous bound
ram_top = ram + (4 << 30)
cur = "?"; rows = []
for line in sys.stdin:
    m = re.search(r"\+-o (.+?)  <class ([A-Za-z0-9_]+)", line)
    if m: cur = m.group(1).strip()
    if "\"IODeviceMemory\"" in line:
        for a, l in re.findall(r"\"address\"=(\d+),\"length\"=(\d+)", line):
            rows.append((int(a), int(l), cur))
rows.sort()
hi = [r for r in rows if r[0] >= 1 << 32]
bad = [r for r in hi if r[0] < ram_top]
print("installed RAM %.1f GB; device memory ranges: %d below 4 GB, %d at or above" % (ram / 2**30, len(rows) - len(hi), len(hi)))
for a, l, n in hi:
    print("  0x%010x +0x%-9x %-24s %s" % (a, l, n, "<== INSIDE RAM" if a < ram_top else ""))
print("VERDICT: %s" % ("%d range(s) overlap RAM: that driver maps RAM pages as device memory" % len(bad) if bad
                       else "no device memory range overlaps RAM in this boot"))
' | tee "$log"
echo "saved: $log"
