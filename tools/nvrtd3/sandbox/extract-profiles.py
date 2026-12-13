#!/usr/bin/python3 -I
# extract-profiles.py <out dir>: pulls the sandbox profiles Chromium (Claude's Electron) and Firefox carry as C strings.
# 2026-11-29 numbering: chromium-1.sb + chromium-gpu1.sb = Chromium GPU process (cat them together);
# firefox-2.sb = RDD (media), firefox-6.sb = GPU process. Numbering follows the order in the binary and may move with
# app updates: the GPU-ish ones mention IOAccelerator (Chromium) or MetalPluginName (Firefox).
import re, sys, os
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
def cstr(b, at):
    s = b.rfind(b'\0', 0, at) + 1; return b[s:b.find(b'\0', at)]
for name, path, pats in [
    ("chromium", "/Applications/Claude.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Electron Framework",
     [rb'\(version 1\)', rb'\(iokit-connection "IOAccelerator"\)']),
    ("firefox", "/Applications/Firefox.app/Contents/MacOS/XUL", [rb'\(version 1\)'])]:
    b = open(path, 'rb').read(); seen = []
    for pat in pats:
        tag = "-gpu" if b'IOAccelerator' in pat else "-"
        k = 0
        for m in re.finditer(pat, b):
            t = cstr(b, m.start())
            if len(t) < 200 or t in seen: continue
            seen.append(t); k += 1
            open(f"{out}/{name}{tag}{k}.sb", 'wb').write(t); print(f"{out}/{name}{tag}{k}.sb", len(t))
