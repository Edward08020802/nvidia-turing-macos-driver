#!/bin/bash
# After a restart through the test starter with the dock + monitor attached: did the MST display come up?
# Also for the standby test (boot-arg nvfbstandby=1): restart WITHOUT the dock, log in, plug the dock in, run this.
# Writes the report to build/nvdpmst/check-<time>.txt as well.
cd "$(dirname "$0")/../.." || exit 1
mkdir -p build/nvdpmst
out=build/nvdpmst/check-$(date +%Y%m%d-%H%M%S).txt
{
  echo "== $(date)   boot $(sysctl -n kern.boottime | sed 's/.*} //')"
  case " $(sysctl -n kern.bootargs) " in *" nvtest=1 "*) echo "starter: TEST";; *) echo "starter: EVERYDAY (driver off, nothing to check)";; esac
  tools/nvdpmst/install.sh --status
  echo; echo "== dock / USB-C"
  ioreg -p IOUSB -w0 | grep -E "40AY|Dock|Billboard" | sed 's/  *<class.*//'
  echo; echo "== NVRMFB log (display scan, MST, hot-plug, mode set)"
  /usr/bin/log show --last boot --predicate 'sender == "NVRMFB"' --style compact 2>/dev/null \
    | awk '{ m = substr($0, index($0, "NVR")); if (!seen[m]++) print }' \
    | grep -E "getDisplays|dpy [0-9]+/|ENUMERATED|look again|kapi event|MST|hot-plug|index [0-9]+ ->|EDID|display 0x.* head|mode|commit|refus|FAILED|fault|not starting|enableController|connect|started on|STANDBY|went away|is back|adopted" \
    | cut -c1-260 | tail -70
  echo; echo "== did WindowServer get the framebuffer? (want: NVAccel not headless, \"GPU: FB: 1 of 1 opened\" for the T2000)"
  /usr/bin/log show --last boot --predicate '(sender == "NVAccel" AND eventMessage CONTAINS "headless check") OR (sender == "NVRM" AND eventMessage CONTAINS "boot hold") OR (process == "WindowServer" AND (eventMessage CONTAINS "GPU: FB:" OR eventMessage CONTAINS "NullMoth:   headless" OR eventMessage CONTAINS "allow-listed"))' --style compact 2>/dev/null \
    | grep -E "^20" | awk '{ m = substr($0, index($0, ") ")); if (!seen[m]++) print }' | cut -c1-230 | head -14
  echo "IOFramebufferUserClient on the T2000 framebuffer: $(ioreg -r -c NVRMNVDAFramebuffer -w0 | grep -c 'class IOFramebufferUserClient')   WindowServer pid: $(pgrep -x WindowServer | tr '\n' ' ')"
  echo; echo "== displays macOS sees"
  system_profiler SPDisplaysDataType 2>/dev/null | grep -vE "^\s*$" | grep -E "^    [A-Z]|Resolution|UI Looks|Main Display|Online|Connection Type|Display Type|^        [A-Za-z0-9].*:$"
  echo; echo "== framebuffers on the T2000"
  ioreg -r -c NVRMNVDAFramebuffer -w0 -d1 2>/dev/null | grep -E "class NVRMNVDAFramebuffer|IOFBDependentIndex|\"IOFBCurrentPixelCount\"|av-signal|display-connect" | cut -c1-200
  echo; echo "== crash reports since boot"
  bt=$(sysctl -n kern.boottime | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
  n=0; for f in /Library/Logs/DiagnosticReports/*.ips /Library/Logs/DiagnosticReports/*.panic ~/Library/Logs/DiagnosticReports/*.ips; do
    [ -f "$f" ] && [ "$(stat -f %m "$f")" -ge "$bt" ] && { echo "$f"; n=$((n+1)); }; done
  echo "$n report(s)"
} 2>&1 | tee "$out"
echo; echo "saved: $out"
