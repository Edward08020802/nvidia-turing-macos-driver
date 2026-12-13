#!/bin/bash
# powerdraw.sh [samples]: average battery power draw in W (AppleSmartBattery InstantAmperage x Voltage), one sample every
# 2 s (default 10). Only meaningful on battery. Written 2026-12-06 for the T2000 power-off test (HANDOFF 21:15).
n=${1:-10}
python3 -I - "$n" <<'EOF'
import subprocess, sys, time, re
n = int(sys.argv[1]); ws = []
for i in range(n):
    out = subprocess.run(['ioreg', '-rn', 'AppleSmartBattery', '-w0'], capture_output=True, text=True).stdout
    a = re.search(r'"InstantAmperage" = (\d+)', out) or re.search(r'"Amperage" = (\d+)', out)
    v = re.search(r'"Voltage" = (\d+)', out); ext = re.search(r'"ExternalConnected" = (\w+)', out)
    amp = int(a.group(1)); amp = amp - 2**64 if amp >= 2**63 else amp
    ws.append(abs(amp) * int(v.group(1)) / 1e6)
    if i < n - 1: time.sleep(2)
print('avg %.2f W over %d samples (min %.1f, max %.1f)%s' % (sum(ws) / n, n, min(ws), max(ws),
      '' if ext and ext.group(1) == 'No' else '  [ON AC: not the system draw]'))
EOF
