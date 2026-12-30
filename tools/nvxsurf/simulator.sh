#!/bin/bash
# Boot one iOS device on the T2000 and verify that its Metal services run there.
# Pass the simulator UDID (xcrun simctl list devices) as the last argument, or set SIM_UDID.
# Partial redraws are normal once NVMTLDriver has tools/nvxsurf/partial.patch (UUID list below). With an older plugin,
# or with --full-redraw, the guest gets CA_DISABLE_DIRTY_REGIONS=1 (the 2026-12-20 workaround for stale strips).
set -euo pipefail
device=${SIM_UDID:-}
restart=0
gui=1
redraw=auto
X=/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver
FIXED_UUIDS=" 882CE805-F4F2-314E-8A1B-260828A05F0A 58361242-6F1B-3756-89B5-948B5918FBB3 4973F23A-6D85-333C-A5D6-B51BC51BED0C 7B53CA9C-5674-327B-8185-ECA3612413DC D777B21D-F86A-30AD-A126-711A0299EC66 "
while [ "$#" -gt 0 ]; do
    case "$1" in
        --restart) restart=1 ;;
        --headless) gui=0 ;;
        --full-redraw) redraw=full ;;
        --partial-redraw) redraw=partial ;;
        --help|-h) echo "usage: $0 [--restart] [--headless] [--full-redraw | --partial-redraw] [device-UDID]"; exit 0 ;;
        *) device=$1 ;;
    esac
    shift
done
[ -n "$device" ] || { echo "Pass a simulator UDID (xcrun simctl list devices)" >&2; exit 2; }
# The plugin is loaded during enumeration even when CoreSimulator picks Intel.
# Match the selected Metal registry ID to the live NVAccel service.
gpu=$(ioreg -rc NVAccel -d1 -w0 | sed -nE 's/.*<class NVAccel, id (0x[0-9a-fA-F]+),.*/\1/p')
[[ $gpu =~ ^0x[[:xdigit:]]+$ ]] || { echo "Expected one NVAccel service" >&2; exit 1; }
device=$(printf '%s' "$device" | tr '[:lower:]' '[:upper:]')
plugin_uuid=$(otool -l "$X" | awk '/uuid/{print $2; exit}')
if [ "$redraw" = auto ]; then
    if [[ $FIXED_UUIDS == *" $plugin_uuid "* ]]; then redraw=partial
    else
        redraw=full
        echo "NVMTLDriver $plugin_uuid lacks the partial-redraw fix, so this boot uses full redraws." >&2
    fi
fi
info=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
wanted = sys.argv[1].upper()
for group in json.load(sys.stdin)["devices"].values():
    for device in group:
        if device["udid"].upper() == wanted:
            print(device["state"], device.get("lastBootedAt", ""))
            sys.exit(0)
sys.exit("No available device with that UDID")
' "$device")
read -r state last_boot <<< "$info"
if [ "$state" = Booted ] && [ "$restart" = 1 ]; then
    xcrun simctl shutdown "$device"
    state=Shutdown
fi
# CoreSimulator reads this preference when starting the render service.
# Restore its original string or absence immediately after the services launch.
boot_discrete() (
    key=FramebufferServerGPUPolicy
    had=0
    if old=$(defaults read com.apple.CoreSimulator "$key" 2>/dev/null); then
        had=1
        case "$old" in automatic|lowPower|discrete|external|headless) ;;
            *) echo "Unrecognized CoreSimulator GPU preference, leaving it untouched" >&2; exit 1 ;;
        esac
    fi
    restore() {
        # Leave concurrent changes in place.
        [ "$(defaults read com.apple.CoreSimulator "$key" 2>/dev/null || true)" = discrete ] || return 0
        if [ "$had" = 1 ]; then
            defaults write com.apple.CoreSimulator "$key" -string "$old"
        else
            defaults delete com.apple.CoreSimulator "$key"
        fi
    }
    trap restore EXIT
    trap 'exit 1' INT TERM HUP
    defaults write com.apple.CoreSimulator "$key" -string discrete
    if [ "$redraw" = full ]; then
        SIMCTL_CHILD_CA_DISABLE_DIRTY_REGIONS=1 xcrun simctl boot "$device"
    else
        env -u SIMCTL_CHILD_CA_DISABLE_DIRTY_REGIONS xcrun simctl boot "$device"
    fi
    sleep 3
)
case "$state" in
    Shutdown) start=$(date '+%Y-%m-%d %H:%M:%S'); boot_discrete ;;
    Booted) start=$(python3 -c 'import datetime, sys
t = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00")).astimezone()
print((t - datetime.timedelta(seconds=2)).strftime("%Y-%m-%d %H:%M:%S"))' "$last_boot") ;;
    *) echo "Simulator is $state. Retry after the transition finishes." >&2; exit 1 ;;
esac
xcrun simctl bootstatus "$device"
full_now=$(xcrun simctl getenv "$device" CA_DISABLE_DIRTY_REGIONS 2>/dev/null || true)
if [ "$redraw" = full ] && [ "$full_now" != 1 ]; then
    echo "This session lacks the full-redraw setting. Use --restart to relaunch the simulated device." >&2
    exit 1
fi
if [ "$redraw" = partial ] && [ "$full_now" = 1 ]; then
    echo "This session was booted with full redraws. It renders correctly; --restart switches it to partial redraws." >&2
fi
# A render process started before the plugin was replaced keeps the old file mapped.
if [ "$redraw" = partial ] && [ "$full_now" != 1 ]; then
    inode=$(stat -f %i "$X")
    mapped=$(lsof -n -P -c SimRenderServer -c SimMetalHost 2>/dev/null | awk '$NF ~ /\/NVMTLDriver$/ {print $(NF-1)}' | sort -u)
    if [ -z "$mapped" ]; then
        echo "No simulator render process has NVMTLDriver mapped." >&2; exit 1
    elif [ "$mapped" != "$inode" ]; then
        echo "A simulator render process still uses an older NVMTLDriver. Use --restart to load $plugin_uuid." >&2; exit 1
    fi
    echo "Partial redraws with NVMTLDriver $plugin_uuid."
fi
/usr/bin/log show --start "$start" --style compact --predicate 'process == "SimMetalHost" AND eventMessage CONTAINS "registryID="' |
    python3 -c 'import sys, re
udid, gpu = sys.argv[1:]
seen = {}
for line in sys.stdin:
    if udid not in line: continue
    match = re.search(r"identifier=([^,]+), registryID=(\d+)", line)
    if match: seen[match[1]] = int(match[2])
if not {"default", "render-server", "system"}.issubset(seen) or set(seen.values()) != {int(gpu, 16)}:
    sys.exit(f"Could not verify NVAccel {gpu}. SimMetalHost reported {seen}. Try --restart if already booted.")
print(f"Verified NVAccel {gpu} for all three Metal services.")' "$device" "$gpu"
if [ "$gui" = 1 ]; then
    open "$(xcode-select -p)/Applications/Simulator.app" --args -CurrentDeviceUDID "$device"
fi
