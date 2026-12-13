#!/usr/bin/env python3
"""Decode what NVProbe read from the T2000 (ioreg -r -c NVProbe) into a hardware map.

Field layouts: NVIDIA open-gpu-doc manuals/turing/tu104 (dev_master NV_PMC_BOOT_0/42, dev_top NV_PTOP_DEVICE_INFO).
Usage: tools/hwmap.py            (reads the live registry)
       tools/hwmap.py file.plist (an `ioreg -a -r -c NVProbe -l` dump)
"""
import plistlib, subprocess, sys

TYPES = {0: "GRAPHICS", 1: "COPY0", 2: "COPY1", 3: "COPY2", 8: "MSPDEC", 9: "MSPPP", 10: "MSVLD", 11: "MSENC",
         12: "VIC", 13: "SEC2", 14: "NVENC0", 15: "NVENC1", 16: "NVDEC", 18: "IOCTRL", 19: "LCE", 20: "GSP", 21: "NVJPG"}


def bits(v, hi, lo):
    return (v >> lo) & ((1 << (hi - lo + 1)) - 1)


def load():
    if len(sys.argv) > 1:
        data = open(sys.argv[1], "rb").read()
    else:
        data = subprocess.check_output(["ioreg", "-a", "-r", "-c", "NVProbe", "-l"])
    entries = plistlib.loads(data)
    if not entries or "NVProbe" not in entries[0]:
        sys.exit("no NVProbe properties (kext not loaded, or it stopped early)")
    return entries[0]["NVProbe"]


def devinfo(top):
    """NV_PTOP_DEVICE_INFO: chains of ENUM / DATA / ENGINE_TYPE words, CHAIN (bit 31) set on all but the last."""
    words = [top.get("%02u" % i, 0) & 0xffffffff for i in range(64)]
    engines, cur = [], {}
    for i, w in enumerate(words):
        kind = bits(w, 1, 0)
        if kind == 0:
            continue
        if kind == 2:      # ENTRY_ENUM
            if bits(w, 5, 5): cur["engine_id"] = bits(w, 29, 26)
            if bits(w, 4, 4): cur["runlist"] = bits(w, 24, 21)
            if bits(w, 3, 3): cur["intr"] = bits(w, 19, 15)
            if bits(w, 2, 2): cur["reset"] = bits(w, 13, 9)
        elif kind == 1:    # ENTRY_DATA
            cur["inst"] = bits(w, 29, 26)
            cur["pri_base"] = bits(w, 23, 12) << 12
            if bits(w, 2, 2): cur["fault_id"] = bits(w, 9, 3)
        elif kind == 3:    # ENTRY_ENGINE_TYPE
            t = bits(w, 30, 2)
            cur["type"] = TYPES.get(t, "type%d" % t)
        if not bits(w, 31, 31):
            if cur: engines.append(cur)
            cur = {}
    return engines


def main():
    p = load()
    m = {k: v & 0xffffffff for k, v in p.get("mmio", {}).items()}
    b0, b42 = m.get("PMC_BOOT_0", 0), m.get("PMC_BOOT_42", 0)
    vram = m.get("PFB_LOCAL_MEMORY_RANGE", 0)
    print("PCI %04x:%04x sub %04x:%04x class/rev 0x%08x" % (p["vendor"], p["device"], p["subsys_vendor"],
                                                            p["subsys_id"], p["class_rev"]))
    print("BAR0 0x%08x  BAR1 0x%x%08x  BAR3 0x%x%08x  ROM 0x%08x" % (
        p["bar0"] & 0xfffffff0, p["bar1_hi"], p["bar1_lo"] & 0xfffffff0, p["bar3_hi"], p["bar3_lo"] & 0xfffffff0,
        p["rom_bar"] & 0xffffffff))
    for name, v in (("PMC_BOOT_0", b0), ("PMC_BOOT_42", b42)):
        print("%-12s 0x%08x  arch 0x%02x impl 0x%x rev %d.%d -> chip 0x%03x" % (
            name, v, bits(v, 28, 24), bits(v, 23, 20), bits(v, 7, 4), bits(v, 3, 0), bits(v, 28, 20)))
    print("VRAM         %d MiB (LOCAL_MEMORY_RANGE 0x%x: mag %d << scale %d)" % (
        (bits(vram, 9, 4) << (bits(vram, 3, 0) + 20)) >> 20, vram, bits(vram, 9, 4), bits(vram, 3, 0)))
    print("PMC_ENABLE   0x%08x (bits set: %s)" % (m.get("PMC_ENABLE", 0),
                                                 [i for i in range(32) if m.get("PMC_ENABLE", 0) >> i & 1]))
    t = (m.get("PTIMER_TIME_1", 0) << 32) | m.get("PTIMER_TIME_0", 0)
    print("PTIMER       %d ns (%.1f s since the GPU timer started)" % (t, t / 1e9))
    print("PCFG mirror  id 0x%08x cmd 0x%08x" % (m.get("PCFG_ID", 0), m.get("PCFG_CMD", 0)))
    if "GFW_BOOT" in m:   # NVProbe v2: GSP boot preconditions (gsp-boot.md step 0)
        g, plm = m["GFW_BOOT"], m.get("GFW_BOOT_PLM", 0)
        print("GFW boot     0x%08x progress 0x%02x%s, PLM 0x%08x (FWSEC lowered read protection: %s)" % (
            g, g & 0xff, " = COMPLETED" if g & 0xff == 0xff else "", plm, "yes" if plm & 1 else "no"))
        print("WPR2         lo 0x%08x hi 0x%08x (%s)" % (m.get("WPR2_ADDR_LO", 0), m.get("WPR2_ADDR_HI", 0),
                                                       "up" if m.get("WPR2_ADDR_HI", 0) else "not up"))
        for f in ("GSP", "SEC2"):
            hw, cpu = m.get(f + "_HWCFG2", 0), m.get(f + "_CPUCTL", 0)
            print("%-4s falcon  mailbox0 0x%08x mailbox1 0x%08x OS 0x%08x CPUCTL 0x%08x (halted %d stopped %d)"
                  " HWCFG2 0x%08x (RISC-V %s)" % (f, m.get(f + "_MAILBOX0", 0), m.get(f + "_MAILBOX1", 0),
                                                  m.get(f + "_OS", 0), cpu, cpu >> 4 & 1, cpu >> 5 & 1, hw,
                                                  "yes" if hw >> 10 & 1 else "no"))
        print("GSP RISC-V   status 0x%08x (%s)" % (m.get("GSP_RISCV_STATUS", 0),
                                                   "active" if m.get("GSP_RISCV_STATUS", 0) & 1 else "inactive"))
    print("\nEngines (NV_PTOP_DEVICE_INFO):")
    print("  %-9s %4s %10s %7s %4s %5s %5s %5s" % ("type", "inst", "pri_base", "runlist", "eng", "intr", "reset",
                                                   "fault"))
    for e in devinfo(p.get("PTOP_DEVICE_INFO", {})):
        f = lambda k: "-" if k not in e else str(e[k])
        print("  %-9s %4s %10s %7s %4s %5s %5s %5s" % (e.get("type", "?"), f("inst"),
              "0x%06x" % e["pri_base"] if "pri_base" in e else "-", f("runlist"), f("engine_id"), f("intr"),
              f("reset"), f("fault_id")))


if __name__ == "__main__":
    main()
