#!/bin/bash
# What works after booting with the nullmoth driver installed. Read-only; writes a report to build/nullmoth/.
# Usage: tools/nullmoth/check.sh        (run from a normal login, not Safe Mode)
cd "$(dirname "$0")/../.." || exit 1
mkdir -p build/nullmoth
OUT=build/nullmoth/check-$(date +%Y%m%d-%H%M%S).txt
V=7C436110-AB2A-4BBB-A880-FE41995C9F82
{
echo "== $(date)  boot $(sysctl -n kern.boottime | sed 's/.*} //')"
echo "== SIP / boot-args"; csrutil status; nvram boot-args
echo "== nullmoth kexts loaded (expect NVRM, NVAccel, NVRMFB, NVRMAGDC; NMXAudio on macOS 26)"
kmutil showloaded --list-only 2>/dev/null | grep -i -E "nullmoth|AMFIPass" || echo "NONE LOADED"
echo "== our own stack must be idle"; kmutil showloaded --list-only 2>/dev/null | grep -E "NVBoot|NVProbe"; pgrep -lx nvgpud || echo "nvgpud not running"
echo "== boot guard"; nvram -p | grep -i nullmoth || echo "no nullmoth NVRAM vars"; tail -5 /Library/NullMoth/bootguard.log 2>/dev/null
echo "== sysctl"; sysctl debug.nvaccelfb 2>&1; sysctl -a 2>/dev/null | grep -E "^debug\.(nv|nm)" | head -40
echo "== IORegistry"; ioreg -l -w0 | grep -E "MetalPluginName|\"model\" = <\"(Quadro|NVIDIA)" | sort | uniq -c
ioreg -rc NVAccel -d1 -w0 2>/dev/null | head -30
echo "== displays"; system_profiler SPDisplaysDataType 2>/dev/null
echo "== WindowServer / app crash reports since boot"
B=$(sysctl -n kern.boottime | sed -n 's/^{ sec = \([0-9]*\),.*/\1/p')
for f in /Library/Logs/DiagnosticReports/* ~/Library/Logs/DiagnosticReports/*; do
  [ -f "$f" ] && [ "$(stat -f %m "$f")" -ge "$B" ] && echo "  $(basename "$f")"
done
echo "== Metal devices + compute test"
[ -x build/nullmoth/metalprobe ] || swiftc -O tools/nullmoth/metalprobe.swift -o build/nullmoth/metalprobe 2>&1 | tail -3
build/nullmoth/metalprobe 2>&1
echo "== Vulkan (NVK) devices + GPU fill/copy test"
[ -x build/nullmoth/vkprobe ] || clang -O1 tools/nullmoth/vkprobe.c -o build/nullmoth/vkprobe 2>&1 | tail -3
VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json build/nullmoth/vkprobe 2>&1 | grep -v -E "^(nvk|nvrm|nvrm_xnu):"
echo "== kernel log, this boot (NVRM / NVAccel / NVRMFB / headless)"
/usr/bin/log show --last boot --predicate 'process == "kernel" AND (eventMessage CONTAINS "NVRM" OR eventMessage CONTAINS "NVAccel" OR eventMessage CONTAINS "nullmoth" OR eventMessage CONTAINS "headless")' --style compact 2>/dev/null | cut -c1-300 | head -150
echo "== plugin log lines (userland)"
/usr/bin/log show --last 10m --predicate 'eventMessage CONTAINS "NVMTL" OR eventMessage CONTAINS "nvmtl"' --style compact 2>/dev/null | cut -c1-300 | tail -40
} > "$OUT" 2>&1
echo "report: $OUT"
grep -E "com\.nullmoth|NONE LOADED|^Metal devices|^Vulkan physical|^- |compute:|fill \+ copy|FAIL|WindowServer-|PASS 2 REACHED" "$OUT" | head -30
