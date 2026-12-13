#!/bin/bash
# Run after a restart through the TEST starter with `tools/nvtest/nvtest-oc.sh --reserve on` and boot-arg nvrmdiag=1.
# Answers three questions, read-only (sudo -n only for the root-only sysctl debug.nvrm_winraw):
#   1. Did OpenCore's reservation of physical 0x101300000-0x101340000 take? OpenCore only logs a failure (the pages
#      can already be in use by firmware), so look at macOS's memory map totals: Reserved should be +256 KB against
#      the 2026-11-15 17:21 boot, which had no reservation.
#   2. Does anything write into the window? macOS never uses reserved pages, so bytes that change between two
#      snapshots come from outside its memory manager (firmware or device DMA, or a mapping made by physical address).
#      debug.nvrm_winraw (nullmoth NVRM, nvrmdiag=1) gives per page: count of non-zero bytes and the first 8 bytes.
#   3. Kernel panics since 2026-11-15 17:21.
# Snapshots go to build/nvwindow/. Run it now and again later (after Firefox, sleep/wake, a dock plug) to compare.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT="$ROOT/build/nvwindow"; mkdir -p "$OUT"
BASE_RES=264548352; WIN=262144     # machdep.memmap.Reserved on the 2026-11-15 17:21 boot (no reservation)
ba=$(sysctl -n kern.bootargs)
boot=$(sysctl -n kern.boottime | sed -E 's/^[{] sec = ([0-9]+),.*/\1/')
echo "== $(date '+%Y-%m-%d %H:%M:%S'), booted $(date -r "$boot" '+%Y-%m-%d %H:%M:%S')"
case " $ba " in *" nvtest=1 "*) echo "starter: TEST" ;; *) echo "starter: EVERYDAY (the reservation is only in the test config)" ;; esac

res=$(sysctl -n machdep.memmap.Reserved)
d=$((res - BASE_RES))
# report of tools/nvwindow/efi NVWindowReserve.efi (volatile NVRAM variable, absent if the driver did not run)
rep=$(nvram 3F2B9C61-5D8E-4A7B-9C1E-2B6F0A4D7E11:NVWindowReserve 2>/dev/null | cut -f2- | python3 -I -c '
import struct, sys, urllib.parse
b = urllib.parse.unquote_to_bytes(sys.stdin.read().strip())
if len(b) != 64: sys.exit(0)
v = struct.unpack("<8Q", b)
st = lambda x: "-" if x == 2**64 - 1 else ("ok" if x == 0 else "0x%x" % x)
print(v[7], "driver: direct %s | image pages %d, free %s, re-reserve %s | tail %d pages, first error %s | %d pages reserved" % (
      st(v[1]), v[2], st(v[3]), st(v[4]), v[5], st(v[6]), v[7]))')
if [ -n "$rep" ]; then
  pages=${rep%% *}; echo "   ${rep#* }"
  if [ "$pages" -gt 0 ] && [ "$d" -eq $((pages * 4096)) ]; then echo "1. reservation: TAKEN ($pages pages; memmap Reserved $res = baseline + $((pages * 4)) KB)"
  elif [ "$pages" -gt 0 ]; then echo "1. reservation: driver reserved $pages pages but memmap Reserved differs by $d bytes (expected $((pages * 4096)))"
  else echo "1. reservation: NOT TAKEN (driver ran, reserved nothing)"; fi
elif [ "$d" -eq "$WIN" ]; then echo "1. reservation: TAKEN (memmap Reserved $res = baseline + 256 KB; no driver report)"
elif [ "$d" -eq 0 ]; then echo "1. reservation: NOT TAKEN (memmap Reserved $res = baseline; no NVWindowReserve report, driver not loaded?)"
else echo "1. reservation: UNCLEAR (memmap Reserved $res, baseline $BASE_RES, difference $d bytes)"; fi

case " $ba " in
  *" nvrmdiag=1 "*)
    snap="$OUT/winraw-boot$boot-$(date +%Y%m%d-%H%M%S).txt"
    if sudo -n sysctl -n debug.nvrm_winraw > "$snap" 2>/dev/null && [ -s "$snap" ]; then
      prev=$(ls -1 "$OUT"/winraw-boot"$boot"-*.txt 2>/dev/null | grep -v -F "$snap" | tail -1)
      echo "2. window bytes: $(grep -m1 'pages all-zero' "$snap" | sed 's/^ *//'), page 0 head $(grep -m1 '0x101300000 ' "$snap" | awk '{print $5, $6}')  (saved $snap)"
      if [ -n "$prev" ]; then
        n=$(diff <(grep '^ *0x' "$prev") <(grep '^ *0x' "$snap") | grep -c '^>')
        if [ "$n" -gt 0 ]; then
          echo "   CHANGED since $(basename "$prev"): $n of 64 pages. Something outside macOS writes there:"
          diff <(grep '^ *0x' "$prev") <(grep '^ *0x' "$snap") | grep '^[<>]' | head -20
        else
          echo "   unchanged since $(basename "$prev")"
        fi
      else
        echo "   first snapshot of this boot; run again later to compare"
      fi
    else
      rm -f "$snap"; echo "2. window bytes: debug.nvrm_winraw not readable (NVRM not started, or sudo -n refused)"
    fi ;;
  *) echo "2. window bytes: boot-arg nvrmdiag=1 missing, nothing to read" ;;
esac

echo "3. panics since 2026-11-15 17:21:"
found=0
for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
  [ -e "$f" ] || continue
  [ "$f" \> /Library/Logs/DiagnosticReports/Kernel-2026-11-15-172116.panic ] || continue
  found=1
  printf '   %s: ' "$(basename "$f")"
  python3 -I -c '
import json, re, sys
t = open(sys.argv[1]).read()
s = json.loads(t[t.find("\n") + 1:]).get("macOSPanicString", "")
m = re.search(r"panic\(cpu \d+ caller [^)]*\): (.{0,110})", s)
p = re.search(r"pid \d+: ([^\n]*)", s)
print((m.group(1) if m else "?") + " | " + (p.group(1) if p else "?"))' "$f" 2>/dev/null || echo "(unreadable)"
done
[ $found = 0 ] && echo "   none"
