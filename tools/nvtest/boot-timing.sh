#!/bin/bash
# Boot timing of the RUNNING boot: kernel start -> login window -> NVIDIA driver claim/settle/go -> WindowServer
# connection -> login screen, plus what can skew the numbers (starter, nvrmsettle, CPU throttling, power source).
# Written 2026-11-23 to compare nvrmsettle=1000 (test starter) with nvrmsettle=10000 (everyday).
# Reference, everyday boot 2026-11-23 10:45 (nvrmsettle=10000, CPU held at ~0.9 GHz by PROCHOT, 7% battery):
#   loginwindow +39.5 s | NVRM claim +52.9 | go done +68.4 (claim->go 15.5 s) | WS connection +82.0 | login screen +92.7
# Reference, everyday boot 2026-11-18 15:18 (nvrmsettle=10000, not throttled):
#   loginwindow +9.2 | NVRM claim +12.2 | go done +27.9 (15.7 s) | WS connection +32.0 | login screen +34.5
# Usage: tools/nvtest/boot-timing.sh   (needs sudo for the throttle line; the rest works without)
PATH=/usr/bin:/bin:/usr/sbin:/sbin
echo "starter:     $(sysctl -n kern.bootargs | tr ' ' '\n' | grep -qx nvtest=1 && echo TEST || echo EVERYDAY)"
echo "nvrmsettle:  $(sysctl -n kern.bootargs | tr ' ' '\n' | grep '^nvrmsettle=' || echo 'not set (driver default)')"
echo "power:       $(pmset -g batt | sed -n '1s/Now drawing from //p') $(pmset -g batt | grep -oE '[0-9]+%; [a-z ]+' | head -1)"
sudo -n powermetrics --samplers cpu_power -i 1000 -n 1 2>/dev/null \
  | grep -E "System Average frequency|CPU LIMIT" | sed 's/^/cpu:         /'
BOOT=$(sysctl -n kern.boottime | sed -n 's/^{ sec = \([0-9]*\),.*/\1/p')
echo "kernel start $(date -r "$BOOT" '+%F %T')"
# Times are the kernel's own clock (machTimestamp = mach_absolute_time, 0 at kernel start, no sleep before login).
# Until 2026-11-27 this script used the log's wall-clock stamps against kern.boottime, which read ~6 s LOW: early in
# the boot the clock still runs on the RTC ("RTC reset likely" from timed) and only gets corrected later. So the
# references above and in HANDOFF.md before 2026-11-27 are wall-clock numbers; compare them with each other only.
# Same boot both ways: loginwindow +6.4 -> +12.5, NVRM claim +9.1 -> +15.1, go done +14.9 -> +21.0,
# WS connection +19.0 -> +25.0, login screen +21.2 -> +27.3.
/usr/bin/log show --last boot --style ndjson --predicate '
  (process == "loginwindow" AND (eventMessage CONTAINS "Login Window Application Started"
     OR eventMessage CONTAINS "login state: WindowServerConnectionMade" OR eventMessage CONTAINS "login state: LoginwindowUIShown"
     OR eventMessage CONTAINS "login state: LoginComplete"))
  OR (process == "kernel" AND (eventMessage CONTAINS "auto-go: go(2) in" OR eventMessage CONTAINS "auto-go: go(2) took"
     OR eventMessage CONTAINS "boot guard:" OR eventMessage CONTAINS "NVRM owns"))' 2>/dev/null \
| python3 -I -c '
import sys, json, re
seen = set()
for line in sys.stdin:
    try: j = json.loads(line)
    except ValueError: continue
    if "machTimestamp" not in j: continue
    msg = re.sub(r"^.*\| \*+ ", "", j.get("eventMessage", ""))   # loginwindow: keep "login state: ..."
    if msg in seen: continue                                      # the kernel lines arrive twice
    seen.add(msg)
    print("  +%6.1f s  %s" % (j["machTimestamp"] / 1e9, msg[:150]))'
echo "(kernel clock; LoginComplete includes the time the password took)"
