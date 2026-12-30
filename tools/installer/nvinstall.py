#!/usr/bin/env python3
"""NVIDIA Turing (Quadro T2000 / TU117) driver installer.

  ./install.sh                         interactive: status, install or uninstall
  ./install.sh list                    the components
  ./install.sh status [--oc DIR]       what is installed (nullmoth add-ons, OpenCore folders) and loaded now
  ./install.sh install COMP... [opts]  build, then install
  ./install.sh uninstall COMP...|all [opts]
  ./install.sh fetch-deps [COMP...]    clone the upstream sources the builds need into ref/ and ext/

Options:
  --oc DIR             the OpenCore folder for the OpenCore components (the folder holding config.plist and
                       OpenCore.efi). Default: ask, listing every OpenCore folder on the EFI partitions.
  --esp DISK           look only on this EFI partition (for example disk0s1)
  --no-build           use what is already in build/
  --dry-run            print every change, write nothing (builds still run unless --no-build)
  --yes                do not ask before changing anything
  --any-boot           allow the nullmoth add-ons outside a test-starter boot (kern.bootargs without nvtest=1)
  --nullmoth-pkg DIR   nullmoth 3.2's unpacked package (pkgroot); default ~/Downloads/nullmoth-3.2/x/pkgroot
  --steam              gpuprefer: also put every installed Steam game on the NVIDIA GPU (Steam must be closed)
  --vbios FILE         gsp: your card's VBIOS dump, to generate tools/nvboot/nvfw_blobs.h (needed for NVBoot.kext)
  --only-target        do not copy kext/driver files into the other OpenCore folders of the same EFI partition
  --force              run without the GPU and driver checks

The nullmoth add-ons change nullmoth's installed files through this repository's own scripts, which check the exact
nullmoth 3.2 build before they touch anything and keep the stock files for --undo. OpenCore changes get a dated
config.plist backup and are recorded in <OpenCore folder>/nvidia-turing.json, which uninstall uses.
EFI partitions the installer mounted are unmounted again before it exits.
"""
import datetime
import difflib
import json
import os
import plistlib
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
TAG = "[nvidia-turing]"
MANIFEST = "nvidia-turing.json"
NVRAM_GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"   # Apple's global NVRAM GUID (boot-args)
HOME = os.path.expanduser("~")

# upstream sources: name -> (url, commit, directory, sparse dirs or None)
REFS = {
    "nullmoth-v3.2": ("https://github.com/nullmoth/nvidia-macos-driver.git", "f9e3dd03c05ad4c8d42bf33bed1134653d3529b2",
                      "ref/nullmoth-v3.2", None, "v3.2"),
    "ogkm-620": ("https://github.com/NVIDIA/open-gpu-kernel-modules.git", "e6a2e01579fbbd1ca2ed43fef2ee2589e9bd8bd9",
                 "ref/open-gpu-kernel-modules-620.70.06", ["src/common", "src/nvidia", "src/nvidia-modeset"], None),
    "vulkan-headers": ("https://github.com/KhronosGroup/Vulkan-Headers.git", "ee2ec5fd83dafce291024683b50dc89219333076",
                       "ref/Vulkan-Headers", None, "v1.4.362"),
    "ogkm-570": ("https://github.com/NVIDIA/open-gpu-kernel-modules.git", "8ec351aeb96a93a4bb69ccc12a542bf8a8df2b6f",
                 "ref/open-gpu-kernel-modules", None, None),
    "linux-firmware": ("https://gitlab.com/kernel-firmware/linux-firmware.git", "6d6bffb1d85a1fe077f26853edce482f6c112f2b",
                       "ref/linux-firmware", ["nvidia/tu102", "nvidia/tu116", "nvidia/tu117"], None),
    "lilu": ("https://github.com/acidanthera/Lilu.git", "0515f40b7f2a096adc85e832a4c6104fbd07f936", "ext/Lilu", None, None),
    "mackernelsdk": ("https://github.com/acidanthera/MacKernelSDK.git", "bfbfbe4cf35979f33ded6c7a8761eb1df091fb39",
                     "ext/MacKernelSDK", None, None),
}


def S(*argv, **kw):
    """A script step: argv relative to ROOT (first item), extra environment, sudo."""
    return {"argv": list(argv), "env": kw.get("env", {}), "sudo": kw.get("sudo", False)}


# group "nullmoth": changes nullmoth 3.2's installed files (macOS side). group "opencore": changes an OpenCore folder.
COMPONENTS = {
    "translator": dict(
        group="nullmoth", gated=False, refs=["nullmoth-v3.2"], tools=["cargo"],
        desc="AIR->SPIR-V translator fixes (GL multisample fetches, texture units, tessellation), LGPL-3.0",
        build=[S("tools/xlate/build32-pub.sh")],
        install=[S("tools/xlate/install32.sh", "build/xlate/rel32-port/libnvmtl_translate.dylib")],
        uninstall=[S("tools/xlate/install32.sh", "--undo")], status=S("tools/xlate/install32.sh", "--status")),
    "metalfix": dict(
        group="nullmoth", gated=True, refs=["nullmoth-v3.2", "vulkan-headers"],
        desc="Metal plugin fix: apps such as Messages no longer crash in objc_getClassList",
        build=[S("tools/nvmtl32/build.sh", "all")],
        install=[S("tools/nvmtl32/install.sh")],
        uninstall=[S("tools/nvmtl32/install.sh", "--undo")], status=S("tools/nvmtl32/install.sh", "--status")),
    "gpuprefer": dict(
        group="nullmoth", gated=False,
        desc="libgpuprefer + gpuprefer-run: run an app (or, with --steam, every Steam game) on the NVIDIA GPU",
        build=[], install=[S("tools/gpuprefer/install.sh")],
        uninstall=[S("tools/gpuprefer/install.sh", "--remove")], status=None),
    "mst": dict(
        group="nullmoth", gated=True, refs=["nullmoth-v3.2", "ogkm-620"],
        desc="NVRMFB with the DisplayPort MST fix (monitor behind a USB-C dock) + copy-path double buffer (no tearing)",
        build=[S("tools/nvdpmst/build32.sh"), S("tools/nvdpmst/build32-dblbuf.sh")],
        install=[S("tools/nvdpmst/install32.sh", env={"NEW": "build/nvdpmst32-dblbuf/NVRMFB.kext"})],
        uninstall=[S("tools/nvdpmst/install32.sh", "--undo")],
        status=S("tools/nvdpmst/install32.sh", "--status", env={"NEW": "build/nvdpmst32-dblbuf/NVRMFB.kext"})),
    "driver": dict(
        group="nullmoth", gated=True, refs=["nullmoth-v3.2", "vulkan-headers"], tools=["cargo"],
        desc="all Metal plugin and translator fixes in one build, with libgpuprefer (replaces translator, metalfix and "
             "gpuprefer's library); run tools/nvplugin/test.sh on the build to check it against the Intel GPU",
        build=[S("tools/nvplugin/build.sh", "all")], install=[S("tools/nvplugin/install.sh", "--untested")],
        uninstall=[S("tools/nvplugin/install.sh", "--undo")], status=S("tools/nvplugin/install.sh", "--status")),
    "rtd3": dict(
        group="nullmoth", manual="tools/nvrtd3/install32.sh",
        desc="runtime power-off of the T2000 (experimental): status only here; install it with tools/nvrtd3/build32.sh "
             "+ install32.sh, which also change the test starter's boot-args",
        build=[], install=[], uninstall=[], status=S("tools/nvrtd3/install32.sh", "--status")),
    "boost": dict(
        group="nullmoth", gated=True,
        desc="BOOST=apps in nvrm610.conf: WindowServer no longer keeps the GPU at full clocks (cooler when docked)",
        build=[], install=[S("tools/nvboost/boostapps.sh", "--apply", sudo=True)],
        uninstall=[S("tools/nvboost/boostapps.sh", "--undo", sudo=True)], status=S("tools/nvboost/boostapps.sh", "--status")),
    "dblbuf": dict(
        group="opencore", needs_comp="mst",
        desc="boot-arg nvfbdblbuf=2: the double buffer of the mst build is on from boot",
        bootargs=["nvfbdblbuf=2"]),
    "windowreserve": dict(
        group="opencore",
        desc="NVWindowReserve.efi: reserves systemd-boot's image pages (pmap_recycle_page panics after wake); only "
             "useful when OpenCore is started from systemd-boot",
        build=[S("tools/nvwindow/efi/build.sh")],
        drivers=[{"name": "NVWindowReserve.efi", "out": "tools/nvwindow/efi/build/NVWindowReserve.efi",
                  "comment": "Reserve phys 0x101300000-0x101340000 (systemd-boot image) as EfiReservedMemoryType"}]),
    "wakeprobe": dict(
        group="opencore", lilu=True, refs=["lilu", "mackernelsdk"],
        desc="NVWakeProbe.kext (Lilu plugin): diagnostics for the NVRM wake panic (probe, not a fix)",
        build=[S("tools/nvwakeprobe/build.sh")],
        kexts=[{"name": "NVWakeProbe.kext", "out": "build/nvwakeprobe/NVWakeProbe.kext",
                "comment": "NVIDIA wake probe: checks the VRAM save file pages before they are freed"}]),
    "gsp": dict(
        group="opencore", gpu="10de:1fb8", refs=["ogkm-570"],
        desc="the from-scratch GSP-RM driver: nvgsp, nvgpud, libnvc + NVProbe.kext (+ NVBoot.kext with --vbios); "
             "inert until you boot with nvprobe=1 / nvboot=1 (and nullmoth off: -nvoff)",
        build=[S("tools/nvgsp/build.sh"), S("tools/nvgpud/build.sh"), S("tools/nvprobe/build.sh")],
        kexts=[{"name": "NVProbe.kext", "out": "build/nvprobe/NVProbe.kext",
                "comment": "Read-only NVIDIA TU117 probe (boot-arg nvprobe=1 to run it)"},
               {"name": "NVBoot.kext", "out": "build/nvboot/NVBoot.kext", "optional": True,
                "comment": "NVIDIA TU117 FWSEC-FRTS stage 1 (boot-arg nvboot=1 to run it)"}],
        bootargs=["nvprobe=0"]),
}
ORDER = ["translator", "metalfix", "gpuprefer", "mst", "boost", "driver", "rtd3", "dblbuf", "windowreserve", "wakeprobe", "gsp"]

DRY = False
ONLY_ESP = None
MOUNTED = []


# ---------------------------------------------------------------- helpers

def say(msg=""):
    print(msg, flush=True)


def die(msg, code=1):
    say("STOP: " + msg)
    raise SystemExit(code)


def q(argv):
    return " ".join(shlex.quote(a) for a in argv)


def run(cmd, check=True, capture=False, env=None, cwd=None):
    r = subprocess.run(cmd, check=False, capture_output=capture, text=True, env=env, cwd=cwd)
    if check and r.returncode != 0:
        detail = (r.stderr or r.stdout or "").strip() if capture else ""
        die("%s failed (exit %d)%s" % (q(cmd), r.returncode, (": " + detail[-800:]) if detail else ""))
    return r


def sudo_prefix(path):
    p = path
    while not os.path.exists(p):
        p = os.path.dirname(p)
    return [] if os.access(p, os.W_OK) else ["sudo"]


def do(cmd, path_for_sudo=None):
    full = (sudo_prefix(path_for_sudo) if path_for_sudo else []) + cmd
    if DRY:
        say("  would run: " + q(full))
        return
    run(full)


def ask(prompt, default=""):
    try:
        a = input(prompt).strip()
    except EOFError:
        a = ""
    return a or default


def confirm(prompt, assume_yes):
    if assume_yes or DRY:
        return True
    return ask(prompt + " Type yes to go on: ").lower() == "yes"


def now_tag():
    return datetime.datetime.now().strftime("%Y%m%d-%H%M%S")


def bootargs_now():
    return run(["sysctl", "-n", "kern.bootargs"], capture=True, check=False).stdout.split()


# ---------------------------------------------------------------- machine and driver checks

def le32(v):
    return int.from_bytes(v[:4], "little") if isinstance(v, bytes) and len(v) >= 2 else None


def nvidia_gpus():
    out = run(["ioreg", "-a", "-r", "-c", "IOPCIDevice", "-d", "1"], capture=True, check=False).stdout
    try:
        devs = plistlib.loads(out.encode()) if out else []
    except Exception:
        return []
    res = []
    for d in devs if isinstance(devs, list) else [devs]:
        if le32(d.get("vendor-id")) == 0x10DE and (le32(d.get("class-code")) or 0) >> 16 == 0x03:
            res.append("10de:%04x" % le32(d.get("device-id")))
    return res


PLUGIN = "/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"
METALFIX_UUIDS = ("F0F48A54-E1A8-38E7-9389-49AFAA38CE0C",   # nullmoth 3.2 as shipped
                  "63E96304-B413-3237-A3DA-0EDEF56F4279")   # 3.2 + tools/nvmtl32 (metalfix)


def plugin_uuid():
    if not os.path.isfile(PLUGIN):
        return None
    out = run(["dwarfdump", "--uuid", PLUGIN], capture=True, check=False).stdout.split()
    return out[1] if len(out) > 1 else None


def nullmoth_version():
    p = "/Library/Extensions/NVRM.kext/Contents/Info.plist"
    try:
        with open(p, "rb") as f:
            return plistlib.load(f).get("CFBundleShortVersionString", "?")
    except OSError:
        return None


# ---------------------------------------------------------------- EFI partitions and OpenCore folders

def diskutil_plist(verb, *rest):
    r = run(["diskutil", verb, "-plist"] + list(rest), capture=True, check=False)
    try:
        return plistlib.loads(r.stdout.encode())
    except Exception:
        return {}


def efi_partitions():
    if ONLY_ESP:
        if diskutil_plist("info", ONLY_ESP).get("Content") != "EFI":
            die("%s is not an EFI partition" % ONLY_ESP)
        yield ONLY_ESP
        return
    for disk in diskutil_plist("list").get("AllDisksAndPartitions", []):
        for p in disk.get("Partitions", []):
            if p.get("Content") == "EFI":
                yield p["DeviceIdentifier"]


def mount_point(part):
    return diskutil_plist("info", part).get("MountPoint") or ""


def mount(part, write):
    mp = mount_point(part)
    if mp and (not write or diskutil_plist("info", part).get("WritableVolume")):
        return mp
    if mp and part in MOUNTED:
        run(["sudo", "diskutil", "unmount", part], capture=True)
    elif mp:
        die("%s is mounted read-only by someone else; unmount it first" % part)
    run(["sudo", "diskutil", "mount"] + ([] if write else ["readOnly"]) + [part], capture=True)
    if part not in MOUNTED:
        MOUNTED.append(part)
    return mount_point(part)


def unmount_ours():
    for part in reversed(MOUNTED):
        subprocess.run(["sync"])
        r = subprocess.run(["sudo", "diskutil", "unmount", part], capture_output=True, text=True)
        say("unmounted %s" % part if r.returncode == 0 else "WARNING: could not unmount %s: %s" % (part, r.stderr.strip()))
    MOUNTED.clear()


def oc_folders_in(efi_dir):
    found = []
    if os.path.isdir(efi_dir):
        for n in sorted(os.listdir(efi_dir)):
            d = os.path.join(efi_dir, n)
            if os.path.isfile(os.path.join(d, "config.plist")) and os.path.isfile(os.path.join(d, "OpenCore.efi")):
                found.append(d)
    return found


def find_oc_folders():
    res = []
    for part in efi_partitions():
        mp = mount(part, False)
        if mp:
            res += [(part, d) for d in oc_folders_in(os.path.join(mp, "EFI"))]
    return res


def choose_oc(args, write):
    if args.oc:
        oc = os.path.abspath(os.path.expanduser(args.oc))
        if not os.path.isfile(os.path.join(oc, "config.plist")):
            die("no config.plist in %s" % oc)
        return oc
    found = find_oc_folders()
    if not found:
        die("no OpenCore folder (EFI/<name>/config.plist + OpenCore.efi) on any EFI partition; use --oc DIR")
    if len(found) == 1 and args.yes:
        part, d = found[0]
    else:
        say("OpenCore folders on this Mac:")
        for i, (p, d) in enumerate(found, 1):
            say("  %d) %s   (%s)" % (i, d, p))
        a = ask("Which one should be changed? [1]: ", "1")
        try:
            part, d = found[int(a) - 1]
        except (ValueError, IndexError):
            die("no such choice: %s" % a)
    if write:
        rel = os.path.relpath(d, mount_point(part))
        d = os.path.join(mount(part, True), rel)
    return d


def siblings_of(oc):
    return [d for d in oc_folders_in(os.path.dirname(oc)) if os.path.realpath(d) != os.path.realpath(oc)]


# ---------------------------------------------------------------- config.plist editing (in memory)

def load_config(oc):
    with open(os.path.join(oc, "config.plist"), "rb") as f:
        return plistlib.load(f)


def kernel_add(cfg):
    return cfg.setdefault("Kernel", {}).setdefault("Add", [])


def uefi_drivers(cfg):
    return cfg.setdefault("UEFI", {}).setdefault("Drivers", [])


def find_entry(lst, key, value):
    for i, e in enumerate(lst):
        if isinstance(e, dict) and e.get(key) == value:
            return i
    return None


def enabled_kext(cfg, name):
    i = find_entry(kernel_add(cfg), "BundlePath", name)
    return i is not None and kernel_add(cfg)[i].get("Enabled", False)


def exec_path(kext_dir):
    with open(os.path.join(kext_dir, "Contents", "Info.plist"), "rb") as f:
        ex = plistlib.load(f).get("CFBundleExecutable")
    return "Contents/MacOS/%s" % ex if ex else ""


def add_kext_entry(cfg, k, kext_dir, notes):
    lst = kernel_add(cfg)
    i = find_entry(lst, "BundlePath", k["name"])
    if i is not None:
        if not lst[i].get("Enabled", False):
            lst[i]["Enabled"] = True
            notes.append("config: %s was disabled, enabled it (#%d)" % (k["name"], i))
        else:
            notes.append("config: %s already listed and enabled (#%d), kept" % (k["name"], i))
        return
    lst.append({"Arch": "x86_64", "BundlePath": k["name"], "Comment": "%s %s" % (k["comment"], TAG),
                "Enabled": True, "ExecutablePath": exec_path(kext_dir), "MaxKernel": "", "MinKernel": "",
                "PlistPath": "Contents/Info.plist"})
    notes.append("config: added Kernel>Add #%d %s" % (len(lst) - 1, k["name"]))


def add_driver_entry(cfg, d, notes):
    lst = uefi_drivers(cfg)
    i = find_entry(lst, "Path", d["name"])
    if i is not None:
        if not lst[i].get("Enabled", False):
            lst[i]["Enabled"] = True
            notes.append("config: UEFI driver %s was disabled, enabled it" % d["name"])
        else:
            notes.append("config: UEFI driver %s already listed and enabled, kept" % d["name"])
        return
    template = next((e for e in lst if isinstance(e, dict)), None)
    entry = {k: v for k, v in (template or {}).items()}       # same keys as this OpenCore version's other entries
    entry.update({"Arguments": "", "Comment": "%s %s" % (d["comment"], TAG), "Enabled": True, "Path": d["name"]})
    for k in ("LoadEarly", "HideVerbose"):
        if k in entry:
            entry[k] = False
    if template is None:
        entry["LoadEarly"] = False
    lst.append(entry)
    notes.append("config: added UEFI>Drivers %s" % d["name"])


def boot_args(cfg):
    return cfg.setdefault("NVRAM", {}).setdefault("Add", {}).setdefault(NVRAM_GUID, {}).get("boot-args", "")


def set_boot_args(cfg, s):
    cfg["NVRAM"]["Add"][NVRAM_GUID]["boot-args"] = s


def add_bootargs(cfg, wanted, notes):
    """Add each boot-arg (replacing another value of the same key); returns the ones added, for uninstall."""
    args = boot_args(cfg).split()
    added = []
    for w in wanted:
        key = w.split("=")[0]
        if w in args:
            notes.append("config: boot-arg %s already set" % w)
            continue
        old = [a for a in args if a.split("=")[0] == key]
        if old:
            notes.append("config: boot-arg %s replaced by %s" % (" ".join(old), w))
        args = [a for a in args if a.split("=")[0] != key] + [w]
        added.append({"arg": w, "replaced": old})
        notes.append("config: added boot-arg %s" % w)
    set_boot_args(cfg, " ".join(args))
    return added


def remove_bootargs(cfg, added, notes):
    args = boot_args(cfg).split()
    for a in added:
        if a["arg"] in args:
            args.remove(a["arg"])
            args += [o for o in a.get("replaced", []) if o not in args]
            notes.append("config: removed boot-arg %s%s" % (a["arg"], (", put back " + " ".join(a["replaced"]))
                                                            if a.get("replaced") else ""))
    set_boot_args(cfg, " ".join(args))


def plist_xml(cfg):
    return plistlib.dumps(cfg, fmt=plistlib.FMT_XML, sort_keys=False).decode("utf-8", "replace").splitlines()


def write_config(oc, old, new):
    c = os.path.join(oc, "config.plist")
    diff = list(difflib.unified_diff(plist_xml(old), plist_xml(new), "config.plist (now)", "config.plist (new)",
                                     n=2, lineterm=""))
    if not diff:
        say("  config.plist: no change")
        return
    if DRY:
        say("  config.plist changes:")
        for line in diff[2:]:
            say("    " + line)
        return
    say("  config.plist: %d lines change (--dry-run shows them)" % sum(1 for l in diff[2:] if l[:1] in "+-"))
    backup = "config.before-nvidia-installer-%s.plist" % now_tag()
    do(["cp", "-X", c, os.path.join(oc, backup)], oc)
    os.makedirs(os.path.join(ROOT, "build", "esp_backups"), exist_ok=True)
    shutil.copyfile(c, os.path.join(ROOT, "build", "esp_backups", "%s-%s" % (os.path.basename(oc), backup)))
    say("  backup: %s (+ build/esp_backups/)" % os.path.join(oc, backup))
    fd, tmp = tempfile.mkstemp(suffix=".plist")
    with os.fdopen(fd, "wb") as f:
        plistlib.dump(new, f, sort_keys=False)
    run(["plutil", "-lint", "-s", tmp])
    do(["cp", "-X", tmp, c], oc)
    os.unlink(tmp)
    run(["plutil", "-lint", "-s", c])


def load_manifest(oc):
    p = os.path.join(oc, MANIFEST)
    if os.path.isfile(p):
        with open(p) as f:
            return json.load(f)
    return {"version": 1, "components": {}}


def save_manifest(oc, m):
    if DRY:
        return
    fd, tmp = tempfile.mkstemp(suffix=".json")
    with os.fdopen(fd, "w") as f:
        json.dump(m, f, indent=1, sort_keys=True)
    do(["cp", "-X", tmp, os.path.join(oc, MANIFEST)], oc)
    os.unlink(tmp)


def copy_into(src, dst_dir, oc_for_sudo):
    dst = os.path.join(dst_dir, os.path.basename(src))
    if DRY:
        return
    if os.path.isdir(src):
        do(["rm", "-rf", dst], oc_for_sudo)
        do(["cp", "-R", "-X", src, dst], oc_for_sudo)
    else:
        do(["mkdir", "-p", dst_dir], oc_for_sudo)
        do(["cp", "-X", src, dst], oc_for_sudo)
    do(["find", dst, "-name", "._*", "-type", "f", "-delete"], oc_for_sudo)
    if os.path.isdir(src):
        ex = exec_path(src)
        if ex:
            run(["cmp", "-s", os.path.join(src, ex), os.path.join(dst, ex)])
    else:
        run(["cmp", "-s", src, dst])


def referenced(cfg, kind, name):
    if kind == "Kexts":
        return find_entry(kernel_add(cfg), "BundlePath", name) is not None
    return find_entry(uefi_drivers(cfg), "Path", name) is not None


# ---------------------------------------------------------------- upstream sources, builds, script steps

def ref_present(name):
    _url, _commit, d, _sparse, _tag = REFS[name]
    return os.path.isdir(os.path.join(ROOT, d))


def fetch_ref(name):
    url, commit, d, sparse, tag = REFS[name]
    path = os.path.join(ROOT, d)
    if os.path.isdir(path):
        say("  %s: already in %s" % (name, d))
        return
    say("  %s: %s %s -> %s%s" % (name, url, commit[:10], d, " (sparse: %s)" % " ".join(sparse) if sparse else ""))
    if DRY:
        return
    run(["git", "init", "-q", path])
    run(["git", "-C", path, "remote", "add", "origin", url])
    if sparse:
        run(["git", "-C", path, "sparse-checkout", "set", "--cone"] + sparse)
    run(["git", "-C", path, "fetch", "-q", "--depth", "1"] + (["--filter=blob:none"] if sparse else []) +
        ["origin", commit])
    run(["git", "-C", path, "checkout", "-q", "FETCH_HEAD"])
    if tag:      # the build scripts check `git describe --tags`
        run(["git", "-C", path, "tag", tag])


def step_env(args, extra=None):
    env = dict(os.environ)
    lilu, ksdk = os.path.join(ROOT, "ext/Lilu/Lilu"), os.path.join(ROOT, "ext/MacKernelSDK")
    if "LILU" not in env and os.path.isdir(lilu):
        env["LILU"] = lilu
    if "KSDK" not in env and os.path.isdir(ksdk):
        env["KSDK"] = ksdk
    if args.nullmoth_pkg:
        env["NULLMOTH32_PKG"] = os.path.abspath(os.path.expanduser(args.nullmoth_pkg))
    if args.any_boot:
        env["NV_ANY_BOOT"] = "1"
    for k, v in (extra or {}).items():
        env[k] = os.path.join(ROOT, v) if v.startswith(("build/", "tools/")) else v
    return env


def run_step(st, args, extra_argv=(), log=None, show=True):
    argv = [os.path.join(ROOT, st["argv"][0])] + [os.path.join(ROOT, a) if a.startswith(("build/", "tools/")) else a
                                                   for a in st["argv"][1:]] + list(extra_argv)
    env = step_env(args, st["env"])
    if st["sudo"]:
        pass_env = ["%s=%s" % (k, env[k]) for k in ("NV_ANY_BOOT", "NULLMOTH32_PKG") if k in env]
        argv = ["sudo", "env"] + pass_env + argv
    shown = " ".join(["%s=%s" % (k, v) for k, v in st["env"].items()] + [q([a.replace(ROOT + "/", "") for a in argv])])
    if DRY and log is None:
        say("  would run: " + shown)
        return 0
    if show:
        say("  running: " + shown)
    if log:
        with open(log, "w") as f:
            r = subprocess.run(argv, cwd=ROOT, env=env, stdout=f, stderr=subprocess.STDOUT)
    else:
        r = subprocess.run(argv, cwd=ROOT, env=env)
    return r.returncode


def build(comps, args):
    for c in comps:
        for st in COMPONENTS[c].get("build", []):
            say("building %s (%s)" % (c, " ".join(st["argv"])))
            log = os.path.join(ROOT, "build", "installer-%s-%s.log" % (c, os.path.basename(st["argv"][0])))
            os.makedirs(os.path.dirname(log), exist_ok=True)
            if run_step(st, args, log=log, show=False) != 0:
                with open(log) as f:
                    tail = f.read()[-1500:]
                die("build of %s failed (log: %s):\n%s" % (c, log, tail))
        if c == "gsp":
            build_nvboot(args)


def build_nvboot(args):
    blobs = os.path.join(ROOT, "tools/nvboot/nvfw_blobs.h")
    if args.vbios:
        rom = os.path.abspath(os.path.expanduser(args.vbios))
        out = os.path.join(ROOT, "p15/fwsec")
        say("  extracting FWSEC from %s -> p15/fwsec/" % rom)
        os.makedirs(out, exist_ok=True)
        run(["/usr/bin/python3", "-I", os.path.join(ROOT, "tools/vbios.py"), rom, "--extract", out], capture=True)
        if not os.path.isfile(os.path.join(out, "fwsec-fwsec_prod-entry9.bin")):
            die("this VBIOS has no FWSEC_PROD at falcon ucode entry 9 (tools/nvboot/gen_fwblobs.py expects the "
                "P15's layout; see tools/vbios.py's listing and adjust the script)")
        if not ref_present("linux-firmware"):
            die("NVBoot needs ref/linux-firmware: ./install.sh fetch-deps gsp")
        run(["/usr/bin/python3", "-I", os.path.join(ROOT, "tools/nvboot/gen_fwblobs.py")], cwd=ROOT, capture=True)
    if os.path.isfile(blobs):
        say("building gsp (tools/nvboot/build.sh)")
        log = os.path.join(ROOT, "build", "installer-gsp-nvboot.log")
        if run_step(S("tools/nvboot/build.sh"), args, log=log, show=False) != 0:
            die("NVBoot build failed (log: %s)" % log)
    else:
        say("  NVBoot.kext skipped: tools/nvboot/nvfw_blobs.h is not there (pass --vbios FILE to generate it)")


def check_outputs(comps):
    for c in comps:
        for item in COMPONENTS[c].get("kexts", []) + COMPONENTS[c].get("drivers", []):
            if not item.get("optional") and not os.path.exists(os.path.join(ROOT, item["out"])):
                die("missing %s (build %s first, or drop --no-build)" % (item["out"], c))
        for st in COMPONENTS[c].get("install", []):
            for a in st["argv"][1:]:
                if a.startswith("build/") and not os.path.exists(os.path.join(ROOT, a)):
                    die("missing %s (build %s first, or drop --no-build)" % (a, c))


def preflight(comps, args, installing):
    problems, notes = [], []
    gpus = nvidia_gpus()
    if not gpus:
        problems.append("no NVIDIA display GPU on the PCI bus")
    nm = nullmoth_version()
    for c in comps:
        comp = COMPONENTS[c]
        if comp["group"] == "nullmoth":
            if nm != "3.2":
                problems.append("%s needs nullmoth 3.2 installed (found: %s); install it with nullmoth's own installer"
                                % (c, nm or "none"))
            if installing and comp.get("manual"):
                problems.append("%s is not installed by this script: use %s (read it first)" % (c, comp["manual"]))
            if installing and comp.get("gated") and "nvtest=1" not in bootargs_now() and not args.any_boot:
                (notes if DRY else problems).append(("a real install would stop here: " if DRY else "") +"%s installs only from a test-starter boot (nvtest=1 in the boot-args); boot that "
                                "entry, or pass --any-boot if you have no second OpenCore entry" % c)
        if comp.get("gpu") and comp["gpu"] not in gpus:
            problems.append("%s is written for the %s GPU (found: %s)" % (c, comp["gpu"], ", ".join(gpus) or "none"))
        if installing and not args.no_build:
            for r in comp.get("refs", []):
                if not ref_present(r) and not (r == "lilu" and os.environ.get("LILU")) and \
                        not (r == "mackernelsdk" and os.environ.get("KSDK")):
                    problems.append("%s needs %s in %s: ./install.sh fetch-deps %s" % (c, r, REFS[r][2], c))
            for t in comp.get("tools", []):
                if shutil.which(t) is None and not os.path.exists(os.path.join(HOME, ".cargo/bin", t)):
                    problems.append("%s needs %s (Rust: https://rustup.rs)" % (c, t))
        if comp.get("needs_comp") and comp["needs_comp"] not in comps and comp["needs_comp"] in COMPONENTS:
            notes.append("%s does something only with %s installed" % (c, comp["needs_comp"]))
    if installing and not args.no_build and run(["xcrun", "-f", "clang"], capture=True, check=False).returncode != 0:
        problems.append("building needs Xcode or the Command Line Tools (xcode-select --install)")
    for n in notes:
        say("note: " + n)
    if problems:
        if args.force and not any("fetch-deps" in p or "needs Xcode" in p or "Rust" in p for p in problems):
            for p in problems:
                say("WARNING (--force): " + p)
        else:
            die("\n  - " + "\n  - ".join(problems))


# ---------------------------------------------------------------- commands

def expand(names, allow_all):
    if allow_all and names == ["all"]:
        return [c for c in ORDER if not COMPONENTS[c].get("manual")]
    bad = [n for n in names if n not in COMPONENTS]
    if bad:
        die("unknown component(s): %s (see ./install.sh list)" % ", ".join(bad))
    return [c for c in ORDER if c in names]


def cmd_list():
    say("nullmoth 3.2 add-ons (change nullmoth's installed files; need nullmoth 3.2):")
    for c in ORDER:
        if COMPONENTS[c]["group"] == "nullmoth":
            say("  %-13s %s" % (c, COMPONENTS[c]["desc"]))
    say("OpenCore components (change one OpenCore folder):")
    for c in ORDER:
        if COMPONENTS[c]["group"] == "opencore":
            say("  %-13s %s" % (c, COMPONENTS[c]["desc"]))
    say("Not handled here: the nullmoth 2.9 scripts (tools/*/install.sh without 32) and tools/nvtest (test starter).")


def cmd_status(args):
    say("== this Mac")
    say("  NVIDIA GPUs: %s; nullmoth: %s; boot: %s" % (
        ", ".join(nvidia_gpus()) or "none", nullmoth_version() or "not installed",
        "test starter (nvtest=1)" if "nvtest=1" in bootargs_now() else "no nvtest=1"))
    for c in ORDER:
        comp = COMPONENTS[c]
        if comp["group"] != "nullmoth":
            continue
        if c == "gpuprefer":
            p = "/usr/local/lib/libgpuprefer.dylib"
            say("  %-13s %s" % (c, "installed (%s)" % p if os.path.isfile(p) else "not installed"))
            continue
        if not nullmoth_version():
            say("  %-13s -" % c)
            continue
        st = comp["status"]
        r = subprocess.run([os.path.join(ROOT, st["argv"][0])] + st["argv"][1:], cwd=ROOT,
                           env=step_env(args, st["env"]), capture_output=True, text=True)
        lines = [l for l in (r.stdout + r.stderr).splitlines() if l.strip()][:4]
        say("  %-13s %s" % (c, ("\n" + " " * 16).join(lines) or "(no status)"))
    folders = [os.path.abspath(os.path.expanduser(args.oc))] if args.oc else [d for _p, d in find_oc_folders()]
    for oc in folders:
        cfg, man = load_config(oc), load_manifest(oc)
        say("== %s" % oc)
        ba = boot_args(cfg).split()
        for c in ORDER:
            comp = COMPONENTS[c]
            if comp["group"] != "opencore":
                continue
            parts = []
            for k in comp.get("kexts", []):
                i = find_entry(kernel_add(cfg), "BundlePath", k["name"])
                parts.append("%s %s" % (k["name"], "not in config" if i is None else
                                        ("enabled" if kernel_add(cfg)[i].get("Enabled") else "DISABLED")))
            for d in comp.get("drivers", []):
                i = find_entry(uefi_drivers(cfg), "Path", d["name"])
                parts.append("%s %s" % (d["name"], "not in config" if i is None else
                                        ("enabled" if uefi_drivers(cfg)[i].get("Enabled") else "DISABLED")))
            for a in comp.get("bootargs", []):
                parts.append("boot-arg %s %s" % (a, "set" if a in ba else "not set"))
            if c in man.get("components", {}):
                parts.append("installer record %s" % man["components"][c].get("installed", "?"))
            say("  %-13s %s" % (c, "; ".join(parts)))


def cmd_fetch(args, comps):
    names = []
    for c in comps or ORDER:
        for r in COMPONENTS[c].get("refs", []) + (["linux-firmware"] if c == "gsp" else []):
            if r not in names:
                names.append(r)
    say("Upstream sources%s:" % (" (dry run)" if DRY else ""))
    for r in names:
        fetch_ref(r)


def efi_install(oc, comps, args):
    sibs = [] if args.only_target else siblings_of(oc)
    old, new, man = load_config(oc), load_config(oc), load_manifest(oc)
    if any(COMPONENTS[c].get("lilu") for c in comps) and not enabled_kext(new, "Lilu.kext"):
        die("this config does not load Lilu.kext; wakeprobe is a Lilu plugin")
    for c in comps:
        comp = COMPONENTS[c]
        before = man.get("components", {}).get(c, {})
        notes = []
        rec = {"installed": datetime.datetime.now().isoformat(timespec="seconds"),
               "siblings": list(before.get("siblings", [])), "bootargs": list(before.get("bootargs", []))}
        items = [("Kexts", k) for k in comp.get("kexts", [])] + [("Drivers", d) for d in comp.get("drivers", [])]
        for kind, item in items:
            src = os.path.join(ROOT, item["out"])
            if not os.path.exists(src):
                notes.append("%s not built, skipped" % item["name"])
                continue
            say("  %s -> %s/%s/" % (item["out"], os.path.basename(oc), kind))
            copy_into(src, os.path.join(oc, kind), oc)
            if kind == "Kexts":
                add_kext_entry(new, item, src, notes)
            else:
                add_driver_entry(new, item, notes)
            for s in sibs:
                entry = [os.path.basename(s), kind, item["name"]]
                if not os.path.exists(os.path.join(s, kind, item["name"])) and entry not in rec["siblings"]:
                    say("  %s -> %s/%s/ (file only)" % (item["out"], os.path.basename(s), kind))
                    copy_into(src, os.path.join(s, kind), s)
                    rec["siblings"].append(entry)
        if comp.get("bootargs"):
            rec["bootargs"] += add_bootargs(new, comp["bootargs"], notes)
        for n in notes:
            say("  " + n)
        man.setdefault("components", {})[c] = rec
    write_config(oc, old, new)
    save_manifest(oc, man)
    if not DRY:
        run(["sync"])


def efi_uninstall(oc, comps):
    old, new, man = load_config(oc), load_config(oc), load_manifest(oc)
    for c in comps:
        comp, notes = COMPONENTS[c], []
        rec = man.get("components", {}).get(c, {})
        for k in comp.get("kexts", []):
            i = find_entry(kernel_add(new), "BundlePath", k["name"])
            if i is not None:
                del kernel_add(new)[i]
                notes.append("config: removed Kernel>Add %s" % k["name"])
            if os.path.exists(os.path.join(oc, "Kexts", k["name"])):
                do(["rm", "-rf", os.path.join(oc, "Kexts", k["name"])], oc)
        for d in comp.get("drivers", []):
            i = find_entry(uefi_drivers(new), "Path", d["name"])
            if i is not None:
                del uefi_drivers(new)[i]
                notes.append("config: removed UEFI>Drivers %s" % d["name"])
            if os.path.exists(os.path.join(oc, "Drivers", d["name"])):
                do(["rm", "-f", os.path.join(oc, "Drivers", d["name"])], oc)
        for sname, kind, name in rec.get("siblings", []):
            s = os.path.join(os.path.dirname(oc), os.path.basename(sname))
            p = os.path.join(s, kind, name)
            if os.path.exists(p) and os.path.isfile(os.path.join(s, "config.plist")) and \
                    not referenced(load_config(s), kind, name):
                do(["rm", "-rf", p], s)
                notes.append("removed the unused copy %s" % p)
        if rec.get("bootargs"):
            remove_bootargs(new, rec["bootargs"], notes)
        elif comp.get("bootargs"):
            notes.append("boot-args: no installer record here, left as they are")
        for n in notes:
            say("  " + n)
        man.get("components", {}).pop(c, None)
    write_config(oc, old, new)
    save_manifest(oc, man)
    if not DRY:
        run(["sync"])


def cmd_install(args, comps):
    preflight(comps, args, True)
    efi = [c for c in comps if COMPONENTS[c]["group"] == "opencore"]
    nm = [c for c in comps if COMPONENTS[c]["group"] == "nullmoth"]
    oc = choose_oc(args, write=not DRY) if efi else None
    if not args.no_build:
        build(comps, args)
    elif "gsp" in comps and args.vbios:
        build_nvboot(args)             # --vbios always generates nvfw_blobs.h and builds NVBoot
    check_outputs(comps)
    say()
    say("Plan%s:" % (" (dry run, nothing is written)" if DRY else ""))
    for c in comps:
        say("  %-13s %s" % (c, COMPONENTS[c]["desc"]))
    if oc:
        say("  OpenCore folder: %s" % oc)
    if nm:
        say("  nullmoth add-ons take effect at the next restart (apps started later get the new plugin/translator)")
    if not confirm("\nInstall these?", args.yes):
        die("nothing changed", 0)
    for c in nm:
        say("== %s" % c)
        for st in COMPONENTS[c]["install"]:
            extra = ["--steam"] if c == "gpuprefer" and args.steam else []
            if run_step(st, args, extra) != 0:
                die("%s: install step failed (see its output above); the components before it stay installed" % c)
    if oc:
        say("== OpenCore: %s" % oc)
        efi_install(oc, efi, args)
    say()
    say("Done%s. Restart%s, then ./install.sh status." % (
        " (dry run)" if DRY else "", " through the OpenCore entry you changed" if oc else ""))


def cmd_uninstall(args, comps):
    preflight([c for c in comps if c != "gsp"], args, False) if not args.force else None
    efi = [c for c in comps if COMPONENTS[c]["group"] == "opencore"]
    nm = [c for c in reversed(comps) if COMPONENTS[c]["group"] == "nullmoth"]
    oc = choose_oc(args, write=not DRY) if efi else None
    say("Remove: %s%s" % (", ".join(comps), (" (OpenCore: %s)" % oc) if oc else ""))
    if not confirm("\nUninstall these?", args.yes):
        die("nothing changed", 0)
    for c in nm:
        say("== %s" % c)
        if c == "metalfix" and not args.force:
            u = plugin_uuid()
            if u and u not in METALFIX_UUIDS:
                say("  skipped: the installed Metal plugin (%s) is not the stock or metalfix one (for example the rtd3 "
                    "build); undo that first with its own script (tools/nvrtd3/install32.sh --undo), or pass --force" % u)
                continue
        for st in COMPONENTS[c]["uninstall"]:
            if run_step(st, args) != 0:
                say("WARNING: %s: undo step failed (see above)" % c)
    if oc:
        say("== OpenCore: %s" % oc)
        efi_uninstall(oc, efi)
    say("Done%s. Restart to unload what was removed." % (" (dry run)" if DRY else ""))


def interactive(args):
    say("NVIDIA Turing driver components:")
    cmd_list()
    a = ask("\n[i]nstall, [u]ninstall, [s]tatus or [q]uit? [s]: ", "s").lower()
    if a.startswith("s"):
        return cmd_status(args)
    if a.startswith("q"):
        return
    names = ask("Components (space separated%s): " % (", or all" if a.startswith("u") else "")).split()
    if not names:
        die("nothing chosen", 0)
    if a.startswith("i"):
        return cmd_install(args, expand(names, False))
    if a.startswith("u"):
        return cmd_uninstall(args, expand(names, True))
    die("unknown choice: %s" % a)


class Args:
    pass


def parse(argv):
    a = Args()
    a.oc = a.esp = a.nullmoth_pkg = a.vbios = None
    a.no_build = a.dry_run = a.yes = a.any_boot = a.steam = a.only_target = a.force = False
    valued = {"--oc": "oc", "--esp": "esp", "--nullmoth-pkg": "nullmoth_pkg", "--vbios": "vbios"}
    pos = []
    it = iter(argv)
    for x in it:
        if x in valued:
            setattr(a, valued[x], next(it, None) or die("%s needs a value" % x))
        elif "=" in x and x.split("=")[0] in valued:
            setattr(a, valued[x.split("=")[0]], x.split("=", 1)[1])
        elif x in ("-h", "--help", "help"):
            say(__doc__)
            raise SystemExit(0)
        elif x.startswith("--"):
            k = x[2:].replace("-", "_")
            if not hasattr(a, k) or k in valued.values():
                die("unknown option %s (./install.sh --help)" % x)
            setattr(a, k, True)
        else:
            pos.append(x)
    return a, pos


def on_sigterm(_sig, _frame):
    raise SystemExit(143)


def main(argv):
    global DRY, ONLY_ESP
    args, pos = parse(argv)
    DRY = args.dry_run
    ONLY_ESP = args.esp.replace("/dev/", "") if args.esp else None
    signal.signal(signal.SIGTERM, on_sigterm)
    if sys.platform != "darwin":
        die("this installer runs on macOS")
    try:
        if not pos:
            interactive(args)
        elif pos[0] == "list":
            cmd_list()
        elif pos[0] == "status":
            cmd_status(args)
        elif pos[0] == "fetch-deps":
            cmd_fetch(args, expand(pos[1:], False))
        elif pos[0] == "install":
            cmd_install(args, expand(pos[1:], False) or die("name the components (./install.sh list)"))
        elif pos[0] == "uninstall":
            cmd_uninstall(args, expand(pos[1:], True) or die("name the components, or all"))
        else:
            die("unknown command %s (./install.sh --help)" % pos[0])
    finally:
        unmount_ours()


if __name__ == "__main__":
    main(sys.argv[1:])
