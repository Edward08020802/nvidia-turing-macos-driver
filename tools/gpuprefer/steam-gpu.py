#!/usr/bin/env python3
"""Make Steam games render on the NVIDIA GPU (P15: Quadro T2000) through the gpuprefer helper library.

Steam keeps per-game launch options in userdata/<account>/config/localconfig.vdf and rewrites that file when it quits,
so Steam must be closed while this runs. Each game's launch options become
    /usr/local/bin/gpuprefer-run %command% [the game's own options]
Steam for Mac does not take NAME=value in launch options (it tried to run "DYLD_INSERT_LIBRARIES=..." as a program:
OS Error 260), so a launcher sets the variable instead. A timestamped backup of the file is written first.

  steam-gpu.py --status            what each installed game is set to (read-only; works with Steam open)
  steam-gpu.py --apply             add the prefix to every installed game
  steam-gpu.py --apply 322170 ...  only these app IDs
  steam-gpu.py --remove [ids]      take the prefix out again (all games, or these)
Per game it can also be switched off from Steam: Properties > Launch Options, delete the gpuprefer-run part.
"""
import datetime
import glob
import os
import re
import shutil
import subprocess
import sys

STEAM = os.path.expanduser('~/Library/Application Support/Steam')
LIB = '/usr/local/lib/libgpuprefer.dylib'
RUNNER = '/usr/local/bin/gpuprefer-run'
SKIP = {'228980'}  # Steamworks Common Redistributables


# ---- minimal Valve KeyValues (text VDF) reader/writer: quoted keys/values, nested { } blocks, // comments ----
def tokens(text):
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c in ' \t\r\n':
            i += 1
        elif c == '/' and text.startswith('//', i):
            i = text.find('\n', i)
            i = n if i < 0 else i
        elif c in '{}':
            yield c
            i += 1
        elif c == '"':
            j, out = i + 1, []
            while j < n and text[j] != '"':
                if text[j] == '\\' and j + 1 < n:
                    out.append({'n': '\n', 't': '\t', '\\': '\\', '"': '"'}.get(text[j + 1], '\\' + text[j + 1]))
                    j += 2
                else:
                    out.append(text[j])
                    j += 1
            if j >= n:
                raise ValueError('unterminated string')
            yield ('s', ''.join(out))
            i = j + 1
        else:
            raise ValueError('unexpected %r at %d' % (c, i))


def parse(text):
    it = tokens(text)
    root = []  # list of [key, value]; value is str or list (block)
    stack = [root]
    pending = None
    for t in it:
        if t == '{':
            if pending is None:
                raise ValueError('block without key')
            block = []
            stack[-1].append([pending, block])
            stack.append(block)
            pending = None
        elif t == '}':
            if pending is not None or len(stack) == 1:
                raise ValueError('unbalanced }')
            stack.pop()
        else:
            if pending is None:
                pending = t[1]
            else:
                stack[-1].append([pending, t[1]])
                pending = None
    if pending is not None or len(stack) != 1:
        raise ValueError('truncated file')
    return root


def esc(s):
    return s.replace('\\', '\\\\').replace('"', '\\"')


def dump(node, depth=0):
    out = []
    for k, v in node:
        tab = '\t' * depth
        if isinstance(v, list):
            out.append('%s"%s"\n%s{\n' % (tab, esc(k), tab))
            out.append(dump(v, depth + 1))
            out.append('%s}\n' % tab)
        else:
            out.append('%s"%s"\t\t"%s"\n' % (tab, esc(k), esc(v)))
    return ''.join(out)


def child(node, key, create=False):
    for kv in node:
        if kv[0].lower() == key.lower() and isinstance(kv[1], list):
            return kv[1]
    if not create:
        return None
    block = []
    node.append([key, block])
    return block


def get(node, key):
    for kv in node:
        if kv[0] == key and isinstance(kv[1], str):
            return kv[1]
    return None


def put(node, key, value):
    for kv in node:
        if kv[0] == key and isinstance(kv[1], str):
            if value is None:
                node.remove(kv)
            else:
                kv[1] = value
            return
    if value is not None:
        node.append([key, value])


# ---- launch option editing ----
# What this tool has ever put in: the launcher, and the first (non-working) DYLD_INSERT_LIBRARIES=... form.
PREFIX_RE = re.compile(r'(^|\s)(/usr/local/bin/gpuprefer-run|DYLD_INSERT_LIBRARIES=\S*libgpuprefer\.dylib)(?=\s|$)')
RUNNER_RE = re.compile(r'(^|\s)/usr/local/bin/gpuprefer-run %command%(?=\s|$)')


def without_prefix(opts):
    opts = PREFIX_RE.sub(' ', opts or '').strip()
    opts = re.sub(r'\s+', ' ', opts)
    return None if opts in ('', '%command%') else opts


def with_prefix(opts):
    if opts and RUNNER_RE.search(opts) and not re.search(r'DYLD_INSERT_LIBRARIES=\S*libgpuprefer', opts):
        return opts.strip()
    rest = without_prefix(opts) or ''
    if '%command%' in rest:
        return rest.replace('%command%', RUNNER + ' %command%', 1)
    return (RUNNER + ' %command% ' + rest).strip()  # plain game arguments go after the command


# ---- Steam files ----
def installed_games():
    libs = [STEAM]
    lf = os.path.join(STEAM, 'steamapps', 'libraryfolders.vdf')
    if os.path.exists(lf):
        with open(lf, encoding='utf-8') as f:
            for p in re.findall(r'"path"\s+"([^"]+)"', f.read()):
                if p not in libs:
                    libs.append(p)
    games = {}
    for lib in libs:
        for m in glob.glob(os.path.join(lib, 'steamapps', 'appmanifest_*.acf')):
            with open(m, encoding='utf-8', errors='replace') as f:
                text = f.read()
            appid = re.search(r'"appid"\s+"(\d+)"', text)
            name = re.search(r'"name"\s+"([^"]*)"', text)
            if appid and appid.group(1) not in SKIP:
                games[appid.group(1)] = name.group(1) if name else '?'
    return games


def configs():
    return sorted(glob.glob(os.path.join(STEAM, 'userdata', '*', 'config', 'localconfig.vdf')))


def steam_running():
    return subprocess.run(['pgrep', '-x', 'steam_osx'], capture_output=True).returncode == 0


def apps_node(tree, create):
    node = tree
    for key in ('UserLocalConfigStore', 'Software', 'Valve', 'Steam', 'apps'):
        node = child(node, key, create)
        if node is None:
            return None
    return node


def main(argv):
    if not argv or argv[0] not in ('--status', '--apply', '--remove'):
        print(__doc__.strip())
        return 2
    mode, ids = argv[0], argv[1:]
    games = installed_games()
    targets = ids or sorted(games)
    if mode != '--status':
        if steam_running():
            print('Steam is running. Quit Steam first (Steam > Quit Steam): it rewrites localconfig.vdf when it exits.')
            return 1
        if mode == '--apply' and not (os.path.exists(LIB) and os.access(RUNNER, os.X_OK)):
            print('%s or %s is missing; run install.sh first.' % (LIB, RUNNER))
            return 1
    for path in configs():
        with open(path, encoding='utf-8') as f:
            text = f.read()
        tree = parse(text)
        apps = apps_node(tree, create=(mode == '--apply'))
        print('%s:' % path.replace(os.path.expanduser('~'), '~'))
        changed = False
        for appid in targets:
            node = child(apps, appid, create=(mode == '--apply')) if apps is not None else None
            old = get(node, 'LaunchOptions') if node is not None else None
            if mode == '--apply':
                new = with_prefix(old)
            elif mode == '--remove':
                new = without_prefix(old) if old is not None else None
            else:
                new = old
            label = '%s %s' % (appid, games.get(appid, '(not installed)'))
            state = ('NVIDIA' if old and RUNNER_RE.search(old) else
                     'BROKEN (old DYLD form)' if old and PREFIX_RE.search(old) else 'default GPU')
            if mode == '--status':
                print('  %-40s %-12s launch options: %s' % (label, state, old if old else '(none)'))
                continue
            if new != old:
                put(node, 'LaunchOptions', new)
                changed = True
                print('  %-40s %r -> %r' % (label, old, new))
            else:
                print('  %-40s unchanged (%r)' % (label, old))
        if changed:
            stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
            backup = path + '.gpuprefer-' + stamp
            shutil.copy2(path, backup)
            out = dump(tree)
            parse(out)  # the file we write must read back
            tmp = path + '.gpuprefer-tmp'
            with open(tmp, 'w', encoding='utf-8') as f:
                f.write(out)
            os.replace(tmp, path)
            print('  written; backup %s' % os.path.basename(backup))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
