#!/bin/bash
# boostapps.sh: nullmoth 3.2's NVRM_610_BOOST=apps switch (CHANGELOG 3.2, #685) as a line in /Library/GPUBundles/nvmtl/nvrm610.conf.
#
# Why (2026-12-12): with the dock monitor on the T2000, WindowServer renews NVK's 3 s BOOST_TO_MAX lease with every frame it
# draws there, so the T2000 never leaves P0 (measured: P0 at 6-9 % busy, fans up). With BOOST=apps WindowServer never asks
# for a boost; every other app still gets one while it submits work (nvk/nvk-boost-apps.patch).
#
# The file form is the bare "BOOST=apps": NVK's conf reader looks for "BOOST=" at the start of a line, so
# "NVRM_610_BOOST=apps" (the environment-variable name) would be ignored there. An update of the driver replaces the conf and
# drops this line (only NVMTL_/NVK_/NVRM_ lines in the user block survive): run --apply again after an update.
# WindowServer reads the file once, when it starts: RESTART after --apply / --undo (a log-out is not enough: WindowServer keeps
# running across log-out on this macOS, checked 2026-12-13).
# One file serves both boots: apply it from the test starter first (memory test-starter-rule).
#
#   tools/nvboost/boostapps.sh [--status]     conf line, T2000 pstate/busy/temp, fans (no sudo needed except the fan read)
#   sudo tools/nvboost/boostapps.sh --apply [apps|0]   test starter only: backs up the conf, sets BOOST=apps (default) or
#                                             BOOST=0 (no process ever boosts; the GPU follows its own idle policy)
#   sudo tools/nvboost/boostapps.sh --undo    any boot: removes the BOOST= line again
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
CONF=/Library/GPUBundles/nvmtl/nvrm610.conf
NVPERF=$ROOT/build/nvperf/nvperf
mode=${1:---status}

line() { grep -E '^BOOST=' "$CONF" 2>/dev/null || true; }

status() {
  echo "boot: $("$ROOT/tools/nvtest/nvtest-oc.sh" --where)"
  l=$(line); echo "conf: ${l:-no BOOST= line (default: every process boosts per burst, WindowServer included)}"
  ws=$(ps -o lstart= -p "$(pgrep -x WindowServer | head -1)" 2>/dev/null || true)
  echo "WindowServer started: ${ws:-?}  (conf changed: $(stat -f '%Sm' "$CONF"))"
  if [ -x "$NVPERF" ]; then "$NVPERF" -i 1000 -n 5 2>/dev/null | sed 's/^/T2000: /' || echo "T2000: nvperf failed"; fi
  t=$(ioreg -r -d1 -c NVAccel -w0 | grep -oE '"Temperature\(C\)"=[0-9]+' | head -1 | cut -d= -f2)
  echo "T2000 temperature: ${t:-?} C"
  echo "displays on the T2000: $(system_profiler SPDisplaysDataType 2>/dev/null | awk '/Quadro/{q=1} q && /Resolution/{print $2"x"$4}' | paste -sd, -)"
  [ -r /var/run/p15fand.state ] && sed 's/^/fans: /' /var/run/p15fand.state
}

case "$mode" in
  --status) status ;;
  --apply)
    [ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
    where=$("$ROOT/tools/nvtest/nvtest-oc.sh" --where)
    case "$where" in TEST*) ;; *) [ "${NV_ANY_BOOT:-0}" = 1 ] || { echo "STOP: $where -- apply from the test starter first"; exit 2; } ;; esac
    val=${2:-apps}
    case "$val" in apps|0) ;; *) echo "value must be apps or 0"; exit 2 ;; esac
    if [ "$(line)" = "BOOST=$val" ]; then echo "already set"; exit 0; fi
    bk=/Library/NullMoth/backup-nvrm610conf-$(date +%Y%m%d-%H%M%S).conf
    cp -p "$CONF" "$bk"
    tmp=$(mktemp "$CONF.XXXXXX")
    grep -vE '^BOOST=' "$CONF" > "$tmp" || true   # an earlier BOOST= line is replaced
    [ -z "$(tail -c1 "$tmp")" ] || echo >> "$tmp"
    echo "BOOST=$val" >> "$tmp"
    chown root:wheel "$tmp"; chmod 644 "$tmp"; mv "$tmp" "$CONF"
    echo "set BOOST=$val (backup $bk); restart the Mac so WindowServer reads it (log-out is not enough)" ;;
  --undo)
    [ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
    [ -n "$(line)" ] || { echo "no BOOST= line, nothing to undo"; exit 0; }
    tmp=$(mktemp "$CONF.XXXXXX")
    grep -vE '^BOOST=' "$CONF" > "$tmp" || true
    chown root:wheel "$tmp"; chmod 644 "$tmp"; mv "$tmp" "$CONF"
    echo "BOOST= line removed; restart the Mac so WindowServer reads it (log-out is not enough)" ;;
  *) echo "usage: $0 [--status | --apply [apps|0] | --undo]"; exit 2 ;;
esac
