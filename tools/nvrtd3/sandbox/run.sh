#!/bin/bash
# run.sh <label> <profile> params... : runs sbxharness, counts its bridges during the hold and after first use
S=$(cd "$(dirname "$0")" && pwd); label=$1; shift
"$S/sbxharness" $HOME/NvidiaTuringDriver/build/nvrtd3/NVMTLDriver.bundle "$@" > "$S/h.out" 2>&1 &
pid=$!
for i in $(seq 1 60); do grep -q HOLD "$S/h.out" && break; sleep 0.25; done; sleep 1
hold=$(ioreg -w0 -l -c IOAccelNVRMBridge -r -d 1 | grep -c "\"pid $pid,")
for i in $(seq 1 80); do grep -q AFTER "$S/h.out" && break; sleep 0.25; done
after=$(ioreg -w0 -l -c IOAccelNVRMBridge -r -d 1 | grep -c "\"pid $pid,")
wait $pid; rc=$?
sed 's/^/    /' "$S/h.out" | grep -v -E 'HOLD|AFTER'
echo "  [$label] bridges while holding GPU info: $hold   after first use: $after   exit $rc"
