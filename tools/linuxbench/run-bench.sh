#!/bin/sh
# vkmark run for Linux boxes: run on each machine, then copy the result folder back.
#   sh run-bench.sh [outdir]     (no root; needs vkmark on PATH)
# Writes <outdir>/<hostname>-<timestamp>/ with GPU/driver info and vkmark output (the "vkmark Score" line).
# Same 1920x1080 size on every machine so the scores compare directly. Uses the headless window
# system, so no desktop session is needed (works from a TTY or over SSH).
set -u
out="${1:-$(dirname "$0")/results}/$(hostname -s)-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$out"

{
  echo "host: $(hostname -s)"; echo "kernel: $(uname -r)"; echo "date: $(date)"
  echo "--- PCI GPUs"; lspci -nn | grep -iE 'vga|3d|display' || echo "(lspci unavailable)"
  echo "--- kernel driver in use"; lspci -k | grep -iA3 -E 'vga|3d' || true
  echo "--- vulkaninfo summary"; vulkaninfo --summary 2>/dev/null | head -60 || echo "(vulkaninfo missing: install vulkan-tools)"
  echo "--- nvidia-smi"; nvidia-smi 2>/dev/null || echo "(no nvidia-smi)"
} > "$out/system.txt" 2>&1

if command -v vkmark >/dev/null 2>&1; then
  vkmark --size 1920x1080 --winsys headless > "$out/vkmark-1080p.txt" 2>&1
  grep "vkmark Score" "$out/vkmark-1080p.txt" | tail -1
else
  echo "vkmark not installed (build from https://github.com/vkmark/vkmark)" | tee "$out/vkmark-missing.txt"
fi
echo "saved -> $out"
