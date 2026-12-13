#!/bin/bash
# port32.sh [--check]: move the P15 from nullmoth 2.9 (+ our changes) to nullmoth 3.2 (+ the same changes, ported).
# Prepared 2026-12-04; see HANDOFF.md entry of that day. Steps, each stops the script on failure:
#   1. nullmoth's own 3.2 installer (~/Downloads/nullmoth-3.2/x/pkgroot/install.sh; package SHA-256 + Ed25519 release
#      signature checked 2026-12-04). Backs up the installed 2.9 kexts/bundles to /Library/NullMoth/backup-<time>.
#   2. tools/nvdpmst/install32.sh: NVRMFB 3.2 with the DisplayPort MST (dock) fix, build/nvdpmst32 (build32.sh; the
#      unpatched source reproduces the shipped 3.2 NVRMFB bit for bit).
#   3. tools/xlate/install32.sh: translator = nullmoth v3.2 + our GL fixes (build/xlate/rel32-port).
#   4. tools/gpuprefer/install.sh: libgpuprefer whose GL kernel bridge recognises the 3.2 plugin (by UUID).
# --check: verify all inputs and run nullmoth's installer with CHECK=1 (test kernel collection); changes nothing.
# Runs only from the TEST starter (kern.bootargs nvtest=1), like every driver change here. Takes effect at the restart.
# Way back to 2.9 (any boot): cd ~/Downloads/nullmoth-2.9/pkgroot && sudo ./install.sh ; tools/nvdpmst/install.sh
# (from the test starter) ; tools/xlate/install.sh build/xlate/rel-align/libnvmtl_translate.dylib ; then restart.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PKG=${NULLMOTH32_PKG:-$HOME/Downloads/nullmoth-3.2/x/pkgroot}
TGZ=$HOME/Downloads/nullmoth-3.2/nullmoth-nvidia-3.2.tar.gz
TGZ_SHA=62c9a9ea9af8c418a1a923becde411f7962b151c742ad64253e37f46607fa26f
FB=$ROOT/build/nvdpmst32/NVRMFB.kext/Contents/MacOS/NVRMFB
FB_MD5=72663e6634dd543638c4c33a7afee09e
XL=$ROOT/build/xlate/rel32-port/libnvmtl_translate.dylib
XL_SHA=c546413f
fail() { echo "STOP: $*"; exit 1; }
step() { echo; echo "== $*"; }

step "0. inputs"
case " $(sysctl -n kern.bootargs) " in *" nvtest=1 "*) echo "   ok  test starter boot";;
  *) [ "${1:-}" = --check ] && echo "   note: everyday boot (fine for --check; the install itself needs the test starter)" \
     || fail "this is the EVERYDAY boot; run from \"macOS NVIDIA TEST (OpenCore)\"";; esac
[ "$(shasum -a 256 "$TGZ" | cut -c1-64)" = "$TGZ_SHA" ] || fail "$TGZ is not the verified 3.2 package"
[ -x "$PKG/install.sh" ] || fail "unpacked package missing at $PKG"
[ "$(md5 -q "$FB")" = "$FB_MD5" ] || fail "MST NVRMFB build missing or changed ($FB)"
[ "$(shasum -a 256 "$XL" | cut -c1-8)" = "$XL_SHA" ] || fail "ported translator missing or changed ($XL)"
codesign --verify "$XL" || fail "ported translator is not signed"
sudo -n true || fail "sudo needs a password here"
echo "   ok  package, MST NVRMFB $FB_MD5, translator $XL_SHA"

if [ "${1:-}" = --check ]; then
  step "1. nullmoth 3.2 installer, check only"
  (cd "$PKG" && sudo env CHECK=1 /bin/bash ./install.sh) | tail -4
  echo; echo "CHECK done: nothing was changed."; exit 0
fi

step "1. nullmoth 3.2 installer"
(cd "$PKG" && sudo /bin/bash ./install.sh) || fail "nullmoth's installer failed (it restores its own backup; see its output)"
step "2. MST NVRMFB"
"$ROOT/tools/nvdpmst/install32.sh" || fail "MST NVRMFB install failed (stock 3.2 NVRMFB stays; the dock monitor may not light)"
step "3. translator"
"$ROOT/tools/xlate/install32.sh" "$XL" || fail "translator install failed (stock 3.2 translator stays)"
step "4. libgpuprefer"
"$ROOT/tools/gpuprefer/install.sh" || fail "libgpuprefer install failed"
step "done"
"$ROOT/tools/nvdpmst/install32.sh" --status
"$ROOT/tools/xlate/install32.sh" --status
echo "NEXT: restart through \"macOS NVIDIA TEST (OpenCore)\", then tools/nullmoth/check.sh, build/gpuprefer/gltess (with"
echo "      DYLD_INSERT_LIBRARIES=/usr/local/lib/libgpuprefer.dylib), and tools/nvdpmst/check.sh with the dock attached."
