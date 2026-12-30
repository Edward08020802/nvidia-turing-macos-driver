#!/bin/bash
# check.sh [seconds]: after the restart that loads the nvsurfin plugin (install.sh), measure the dock monitor while a video
# plays on it. Read-only. Prints which starter booted, which plugin WindowServer has loaded, how many frames reached the
# panel per second and how long each stayed (refreshes at 60 Hz), BAR1-refused surfaces per second, where WindowServer's
# main thread spends its time (sudo sample) and the plugin's errors in the system log since boot.
# Written 2026-12-17 for the laggy dock monitor during video. Start the video first (same
# kind as before: Firefox, on the dock monitor), let it play for a few seconds, then run this; it takes about
# [seconds] (default 10) + 8 s. Full sample: build/nvsurfin/check-<time>-sample.txt
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SECS=${1:-10}
OUT=$ROOT/build/nvsurfin; mkdir -p "$OUT"; TS=$(date +%Y%m%d-%H%M%S); SMP=$OUT/check-$TS-sample.txt
sudo -n true 2>/dev/null || { echo "STOP: sudo needs a password here (sample needs root)"; exit 2; }
echo "== $(date '+%Y-%m-%d %H:%M:%S'), up since $(sysctl -n kern.boottime | sed 's/.*} //')"
"$ROOT/tools/nvtest/nvtest-oc.sh" --where 2>&1 | tail -1
"$ROOT/tools/nvsurfin/install.sh" --status | head -1 | sed 's/^/on disk: /'
grep -E '^NVMTL_(SURFIN_ASYNC|SURF_KEEP_MS|SURF_KEEP_MB)=' /Library/GPUBundles/nvmtl/nvrm610.conf 2>/dev/null | sed 's/^/conf: /'
WS=$(pgrep -x WindowServer) || { echo "STOP: no WindowServer"; exit 2; }
K="frames debug.nvrmfb_dblbuf_frames shown1 debug.nvrmfb_dblbuf_shown_1 shown2 debug.nvrmfb_dblbuf_shown_2
   shown3 debug.nvrmfb_dblbuf_shown_3 shown4 debug.nvrmfb_dblbuf_shown_4plus refused debug.nvrmfb_vram_refused_budget
   flipfails debug.nvrmfb_dblbuf_flip_fails waitfails debug.nvrmfb_dblbuf_wait_fails"
snap() { local n k; set -- $K; while [ $# -ge 2 ]; do n=$1 k=$2; shift 2; printf '%s=%s ' "$n" "$(sysctl -n "$k" 2>/dev/null || echo 0)"; done; }
[ "$(sysctl -n debug.nvrmfb_dblbuf 2>/dev/null)" = 1 ] || echo "NOTE: debug.nvrmfb_dblbuf is not 1: frame counters below stay 0"
A=$(snap); sleep "$SECS"; B=$(snap)
sudo -n sample "$WS" 4 -file "$SMP" >/dev/null 2>&1 || echo "NOTE: sample failed"
python3 - "$SECS" "$A" "$B" "$SMP" <<'PY'
import re, sys
secs = float(sys.argv[1]); a = dict(x.split('=') for x in sys.argv[2].split()); b = dict(x.split('=') for x in sys.argv[3].split())
d = {k: int(b[k]) - int(a[k]) for k in a}
fr = d['frames']; fps = fr / secs
print(f"frames on the panel: {fr} in {secs:.0f} s = {fps:.1f}/s   (before the fix, 12-17 18:44: ~24/s)")
if fr:
    sh = [d['shown1'], d['shown2'], d['shown3'], d['shown4']]
    print("  each frame stayed 1 / 2 / 3 / 4+ refreshes: " + " / ".join(f"{100*x/fr:.0f}%" for x in sh)
          + "   (even 24 fps video = about half 2, half 3; 30 fps = all 2; 60 fps = all 1)")
print(f"BAR1-refused surfaces: {d['refused']/secs:.0f}/s   (before: ~95/s; the fix keeps reusing them, so this may stay)")
if d['flipfails'] or d['waitfails']: print(f"NOTE: dblbuf flip fails +{d['flipfails']}, wait fails +{d['waitfails']}")
try: lines = open(sys.argv[4], errors='replace').read().splitlines()
except OSError: sys.exit(0)
uuid = next((re.search(r'<([0-9A-F-]{36})>', l).group(1) for l in lines if 'com.nullmoth.NVMTLDriver' in l and '<' in l), None)
names = {'4973F23A-6D85-333C-A5D6-B51BC51BED0C': 'WITH the fix + simulator scheduling + partial redraws + texture fixes + stage-in', '58361242-6F1B-3756-89B5-948B5918FBB3': 'WITH the fix + simulator scheduling + partial redraws + texture fixes', '882CE805-F4F2-314E-8A1B-260828A05F0A': 'WITH the fix + simulator scheduling + partial redraws', '7535BE47-E1B2-309A-8029-13FB574C013B': 'WITH the fix + simulator scheduling', '6EB566D9-2A1B-37BF-A2CE-D389ED56B0F2': 'WITH the fix', '20FD2AA7-EF5A-3232-BC19-E52E74DFB2C3': 'OLD plugin, no fix (not restarted?)'}
print(f"WindowServer's plugin: {uuid} = {names.get(uuid, 'unknown') if uuid else 'not loaded (WindowServer not on the T2000?)'}")
# main-thread call tree: inclusive samples per function, nested repeats of the same function counted once
rows, inmain = [], False
for l in lines:
    if re.match(r'\s{4}\d+ Thread_\d+', l): inmain = 'ws_main_thread' in l; continue
    if inmain:
        m = re.match(r'^([\s+!:|]*?)(\d+) (.+?)(?:  \(in |  load address|\s*\[0x|$)', l)
        if not m: inmain = False if not l.strip() else inmain; continue
        rows.append((len(m.group(1)), int(m.group(2)), m.group(3).strip()))
if not rows: sys.exit(0)
tot = sum(c for dep, c, n in rows if dep == min(r[0] for r in rows))
def incl(sub):
    s, stack = 0, []
    for dep, c, n in rows:
        while stack and stack[-1][0] >= dep: stack.pop()
        if sub in n and not any(sub in x for _, x in stack): s += c
        stack.append((dep, n))
    return s
idle, stack = 0, []
for dep, c, n in rows:
    while stack and stack[-1][0] >= dep: stack.pop()
    if n.startswith('mach_msg') and stack and stack[-1][1].startswith('CGXRunOneServicesPass'): idle += c
    stack.append((dep, n))
pc = lambda x: 100.0 * x / tot
upd = incl('CGXUpdateDisplay')
print(f"WindowServer main thread: {pc(tot-idle):.0f}% busy   (before: ~75%)")
if fps: print(f"  compositing: {pc(upd):.0f}% = {pc(upd)*10/fps:.1f} ms per frame on the panel   (before: ~31 ms; 60 Hz needs < 16.7)")
for lab, sub, was in [('wait for surface uploads (nvmtl_vk_submit_wait_at)', 'nvmtl_vk_submit_wait_at', '~24%'),
                      ('new texture per surface (newTextureWithDescriptor:iosurface)', 'newTextureWithDescriptor:iosurface', '~25%'),
                      ('surface-in copies (nvmtl_vk_image_write_host)', 'nvmtl_vk_image_write_host', ''),
                      ('IOSurface lock (IOSurfaceClientLock)', 'IOSurfaceClientLock', '~6%')]:
    print(f"  {lab}: {pc(incl(sub)):.0f}%" + (f"   (before: {was})" if was else ""))
print(f"  ({tot} main-thread samples in 4 s; full sample: {sys.argv[4]})")
PY
BOOT=$(sysctl -n kern.boottime | sed 's/^{ sec = \([0-9]*\).*/\1/'); UPM=$(( ($(date +%s) - BOOT) / 60 + 1 )); [ $UPM -gt 180 ] && UPM=180
echo "== WindowServer plugin lines in the system log, last $UPM min (the refused/copied lines are normal with BAR1 full):"
log show --last "${UPM}m" --predicate 'process == "WindowServer" AND eventMessage CONTAINS "NullMoth"' --style compact 2>/dev/null \
  | grep -v '^Timestamp' > "$OUT/check-$TS-log.txt"
echo "  $(wc -l < "$OUT/check-$TS-log.txt" | tr -d ' ') lines; worrying (lost/fence/fault/timeout/abort/hang): $(grep -ciE 'lost|fence|fault|time.?out|abort|(^|[^c])hang' "$OUT/check-$TS-log.txt")"
grep -iE 'lost|fence|fault|time.?out|abort|(^|[^c])hang' "$OUT/check-$TS-log.txt" | tail -6 | cut -c1-220 | sed 's/^/  /'
echo "== WindowServer reports since boot (.ips = crash or hang; .diag = only a resource report):"
find /Library/Logs/DiagnosticReports -maxdepth 1 -name 'WindowServer*' -newermt "$(date -r "$BOOT" '+%Y-%m-%d %H:%M:%S')" 2>/dev/null | sed 's/^/  /'
echo "== done"
