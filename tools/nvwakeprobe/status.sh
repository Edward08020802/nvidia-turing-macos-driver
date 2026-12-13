#!/bin/bash
# Report what NVWakeProbe saw. Changes nothing. Uses sudo only for vmmap on another user's process.
#   status.sh          counters, the recorded pages and their mappers, and for each user-space mapper the
#                      region of that process that holds the address (vmmap)
# Saved to build/nvwakeprobe/status-<time>.txt as well.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
out=$(ioreg -rc NVWakeProbe -w0)
[ -n "$out" ] || { echo "NVWakeProbe is not loaded (everyday boot, -nvwpoff, or not installed)"; exit 1; }
mkdir -p "$ROOT/build/nvwakeprobe"
log="$ROOT/build/nvwakeprobe/status-$(date +%Y%m%d-%H%M%S).txt"
{
  echo "== NVWakeProbe $(date '+%Y-%m-%d %H:%M:%S'), boot-args: $(sysctl -n kern.bootargs)"
  echo "$out" | grep -E '"(VersionInfo|Routed|SelfTest|AllCallers|NVRMRangeStart|NVRMRangeEnd|Frees4MBSeen|ChunksInspected|PagesInspected|PagesClean|PagesNotResident|PagesWithForeignMapper|PagesUnmanaged|PagesInUpstreamWindow|ChunksKept|LowestPhysicalPage|HighestPhysicalPage|EventCount)"' | sed 's/^[ |]*//'
  ev=$(echo "$out" | sed -n 's/.*"Events" = (\(.*\))$/\1/p')
  if [ -z "$ev" ]; then
    echo "no events: no save-file page had a foreign mapper (or no sleep/wake happened since boot)"
  else
    echo "== events"
    echo "$ev" | sed 's/","/"\n"/g' | tr -d '"'
    echo "== regions that hold those addresses"
    echo "$ev" | grep -oE 'pid [0-9]+ \([^)]*\)@0x[0-9a-f]+' | sort -u | head -40 | while read -r _ pid name at; do
      addr=${at#@}
      echo "-- pid $pid $name $addr"
      sudo -n vmmap "$pid" 2>/dev/null | python3 -I -c '
import re, sys
v = int(sys.argv[1], 16)
for line in sys.stdin:
    m = re.search(r"\b([0-9a-f]{6,16})-([0-9a-f]{6,16})\b", line)
    if m and int(m.group(1), 16) <= v < int(m.group(2), 16):
        print("   " + line.rstrip())
' "$addr" || echo "   (vmmap failed)"
    done
  fi
  echo "== kernel log lines of the probe (last boot)"
  /usr/bin/log show --last boot --predicate 'processID == 0 AND (eventMessage CONTAINS "NVWakeProbe" OR eventMessage CONTAINS "nvwp" OR eventMessage CONTAINS "VRAM save file closed")' --style compact 2>/dev/null | tail -40
} | tee "$log"
echo "saved: $log"
