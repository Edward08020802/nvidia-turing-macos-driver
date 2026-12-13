#!/usr/bin/env python3
"""lazymethods.py: list the Objective-C methods of NVMTLDevice (all @implementation NVMTLDevice blocks and categories) in a
plugin source tree, with whether each starts with NVMTL_LAZY_DEVICE().

  lazymethods.py list <plugin dir>                 selector<TAB>file<TAB>macro(0/1)<TAB>body md5 (macro removed)
  lazymethods.py apply <plugin dir> <keep-lazy.txt>  add NVMTL_LAZY_DEVICE() to every NVMTLDevice instance method whose
                                                   selector is NOT listed in keep-lazy.txt (one selector per line, # comments)

Used for the 3.2 port of plugin-lazy.patch (2026-12-06): the 2.9 patch put the macro on 93 methods and left 64 audited
capability methods without it. Porting by selector, not by hunk, means a method 3.2 added gets the macro (makes the device
first = the eager behaviour, only later), and only methods audited as device-free stay lazy."""
import hashlib, os, re, sys

FILES = None   # every .m file in the plugin dir

def methods(path):
    src = open(path, encoding='utf-8', errors='surrogateescape').read()
    out = []
    for im in re.finditer(r'^@implementation NVMTLDevice\b[^\n]*\n', src, re.M):
        start = im.end()
        end = src.find('\n@end', start)
        block_off = start
        block = src[start:end]
        for m in re.finditer(r'^([-+]) ?\(', block, re.M):
            # signature runs to the first '{' at brace depth 0 (outside parentheses)
            i = m.start(); depth = 0; j = i
            while j < len(block):
                c = block[j]
                if c == '(': depth += 1
                elif c == ')': depth -= 1
                elif c == '{' and depth == 0: break
                elif c == ';' and depth == 0: j = -1; break   # a declaration, not a definition
                j += 1
            if j < 0 or j >= len(block): continue
            sig = block[i:j]
            # body: matching brace
            k = j; d = 0
            while k < len(block):
                if block[k] == '{': d += 1
                elif block[k] == '}':
                    d -= 1
                    if d == 0: break
                k += 1
            body = block[j:k + 1]
            s = re.sub(r'\([^()]*(\([^()]*\)[^()]*)*\)', ' ', sig[1:])   # drop the (types)
            parts = re.findall(r'([A-Za-z_][A-Za-z0-9_]*)\s*:', s)
            sel = ''.join(p + ':' for p in parts) if parts else s.split()[0]
            macro = 'NVMTL_LAZY_DEVICE();' in body[:200]
            norm = re.sub(r'\s+', ' ', body.replace(' NVMTL_LAZY_DEVICE();', '').replace('NVMTL_LAZY_DEVICE();', ''))
            out.append(dict(kind=m.group(1), sel=sel, file=os.path.basename(path), macro=macro,
                            md5=hashlib.md5(norm.encode('utf-8', 'surrogateescape')).hexdigest()[:12],
                            brace=block_off + j))
    return out

def all_methods(d):
    res = []
    for f in sorted(os.listdir(d)):
        if f.endswith('.m'): res += methods(os.path.join(d, f))
    return res

if __name__ == '__main__':
    cmd, d = sys.argv[1], sys.argv[2]
    if cmd == 'list':
        for m in all_methods(d):
            print(f"{m['kind']}{m['sel']}\t{m['file']}\t{int(m['macro'])}\t{m['md5']}")
    elif cmd == 'apply':
        keep = set()
        for ln in open(sys.argv[3]):
            ln = ln.split('#')[0].strip()
            if ln: keep.add(ln)
        added = 0
        for f in sorted(os.listdir(d)):
            if not f.endswith('.m'): continue
            p = os.path.join(d, f)
            ms = [m for m in methods(p) if m['kind'] == '-' and not m['macro'] and ('-' + m['sel']) not in keep]
            if not ms: continue
            src = open(p, encoding='utf-8', errors='surrogateescape').read()
            for m in sorted(ms, key=lambda m: -m['brace']):
                b = m['brace']; assert src[b] == '{'
                src = src[:b + 1] + ' NVMTL_LAZY_DEVICE();' + src[b + 1:]
                added += 1
            open(p, 'w', encoding='utf-8', errors='surrogateescape').write(src)
        print(f"added NVMTL_LAZY_DEVICE() to {added} methods")
