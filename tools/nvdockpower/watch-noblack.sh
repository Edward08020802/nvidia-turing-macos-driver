#!/bin/bash
# watch-noblack.sh [SECONDS=60]: is the black-flash fix loaded, and does it hold? Only reads. Black frames must stay 0 while in use.
s=${1:-60}; K="iop_ok scanout_ce_frames iop_blank iop_copy_skip scanout_ce_stale_avoided scanout_ce_lock_waits scanout_ce_lock_misses surface_gpu_timeouts scanout_ce_fails scanout_ce_lockfree"
sysctl -n debug.nvaccel_scanout_ce_lockfree >/dev/null 2>&1 || { echo "the lock-free version is NOT loaded (restart?)"; exit 1; }
get() { for k in $K; do sysctl -n debug.nvaccel_$k; done | tr '\n' ' '; }
a=($(get)); sleep "$s"; b=($(get)); i=0
echo "in $s s (and since the start of the Mac):"
for t in "frames shown" "  by the graphics chip" "one-colour frames by the CPU" "frames dropped" "old copies avoided" "frames that waited for the lock" "frames that gave up on it" "unfinished after waiting" "failed copies" "copied without the lock"; do
  printf '%-32s %6d  (%d)\n' "$t" $((b[i]-a[i])) "${b[i]}"; i=$((i+1)); done
echo "longest wait for the lock: $(( $(sysctl -n debug.nvaccel_scanout_ce_lock_us_max) / 1000 )) ms; copy on the graphics chip: $(sysctl -n debug.nvaccel_scanout_ce_us_avg) us on average"
