#!/bin/bash
# Stale-region check for the booted iPhone simulator (run after the device is booted).
# Pins the status-bar clock, captures a home-screen reference, then opens and closes a
# list of apps, toggles the clock (a small partial update) on the home screen and inside
# Settings, and toggles dark mode. Each "back to the same state" capture is compared with
# the matching reference by imgdiff. usage: cycles.sh outdir device-UDID
set -uo pipefail
out=$1; device=${2:?usage: cycles.sh outdir device-UDID}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out"; cd "$out"
diff=$PWD/imgdiff
[ -x "$diff" ] || clang -fobjc-arc -O2 -framework Foundation -framework CoreGraphics -framework ImageIO \
    "$here/imgdiff.m" -o "$diff" || exit 1
date '+%Y-%m-%d %H:%M:%S' > start
sim() { xcrun simctl "$@" 2>&1 | grep -v '^nv' ; }
cap() { xcrun simctl io "$device" screenshot "$1.png" >/dev/null 2>&1 || echo "screenshot $1 failed"; }
fail=0; checks=0; settled=0
check() {   # check name reference capture: zero differing pixels expected
    # A mismatch is captured again 8 s later: a slow transition settles, a stale region stays.
    local r; checks=$((checks + 1)); r=$("$diff" "$2.png" "$3.png" 24 -mask "$3-diff.png")
    printf '%-28s %s\n' "$1" "$(head -1 <<<"$r")" | tee -a summary.txt
    [ "$(head -1 <<<"$r")" = "0 px differ" ] && return 0
    tail -n +2 <<<"$r" >> summary.txt
    sleep 8; cap "$3-later"
    r=$("$diff" "$2.png" "$3-later.png" 24 -mask "$3-later-diff.png")
    printf '%-28s %s\n' "  8 s later" "$(head -1 <<<"$r")" | tee -a summary.txt
    if [ "$(head -1 <<<"$r")" != "0 px differ" ]; then fail=$((fail + 1)); tail -n +2 <<<"$r" >> summary.txt
    else settled=$((settled + 1)); fi
}
: > summary.txt
sim bootstatus "$device" > status.log
# SpringBoard keeps a permission alert up after its app quits; grant the one Maps asks for at first launch.
sim privacy "$device" grant location com.apple.Maps
sim status_bar "$device" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularMode notSupported
sleep 8
cap ref
apps=(com.apple.Preferences com.apple.mobilecal com.apple.mobileslideshow com.apple.reminders com.apple.Maps
      com.apple.Health com.apple.Passbook com.apple.news com.apple.mobilesafari com.apple.MobileSMS com.apple.Preferences)
n=0
for app in "${apps[@]}"; do
    n=$((n + 1)); tag=$(printf '%02d-%s' "$n" "${app##*.}")
    sim launch "$device" "$app" > "$tag.launch.log"
    sleep 12
    cap "$tag-open"
    sim terminate "$device" "$app" >> "$tag.launch.log"
    sleep 8
    cap "$tag-back"
    check "$tag back home" ref "$tag-back"
done
# Clock change on the home screen: only the time should be redrawn, then put back.
sim status_bar "$device" override --time 10:52; sleep 4; cap clock-home
"$diff" ref.png clock-home.png 24 | head -1 | sed 's/^/clock changed (expect status bar only): /' | tee -a summary.txt
sim status_bar "$device" override --time 9:41; sleep 4; cap clock-home-back
check "clock back on home" ref clock-home-back
# The same inside Settings.
sim launch "$device" com.apple.Preferences > settings2.launch.log; sleep 12; cap inapp-ref
sim status_bar "$device" override --time 10:52; sleep 4; cap inapp-clock
sim status_bar "$device" override --time 9:41; sleep 4; cap inapp-back
check "clock back in Settings" inapp-ref inapp-back
sim terminate "$device" com.apple.Preferences >> settings2.launch.log; sleep 8; cap settings2-back
check "Settings closed again" ref settings2-back
# Appearance round trip redraws everything, then everything again.
sim ui "$device" appearance dark; sleep 6; cap dark
sim ui "$device" appearance light; sleep 6; cap light
check "dark then light" ref light
sim status_bar "$device" clear
echo "$fail of $checks comparisons still different after 8 s ($settled more settled late)" | tee -a summary.txt
find ~/Library/Logs/DiagnosticReports -newer start \( -name 'SimMetalHost*' -o -name 'SimRenderServer*' -o -name 'WidgetRenderer*' \
    -o -name 'SpringBoard*' -o -name 'backboardd*' -o -name 'Preferences*' \) 2>/dev/null | tee crashes.txt
[ -s crashes.txt ] && echo "crash reports above" || echo "no new crash reports"
