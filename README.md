# NVIDIA Turing on macOS (Lenovo ThinkPad P15 Gen 1)

Work on getting the NVIDIA dGPU of a Lenovo ThinkPad P15 Gen 1 (Quadro T2000 Mobile, TU117, `10de:1fb8`, 4 GiB)
going under macOS 26 on an OpenCore install. The panel is wired to the Intel iGPU, so the NVIDIA GPU is used for
compute, offload rendering and external displays.

> Unofficial hobby project. Not affiliated with or endorsed by NVIDIA, Apple, Lenovo or NullMoth Systems.
> Everything here loads kernel code or changes boot settings: it can panic or hang your Mac. Keep a second,
> known-good boot entry and read each script before running it.

There are two parts: a from-scratch GSP-RM driver, and fixes for NullMoth's driver. `install.sh` installs both.

## Installing

```bash
./install.sh list                                   # the components
./install.sh status                                 # what is installed now (and which nullmoth build)
./install.sh fetch-deps translator metalfix mst     # clone the upstream sources those builds need
./install.sh install translator metalfix gpuprefer mst boost --dry-run
./install.sh install translator metalfix gpuprefer mst boost
./install.sh fetch-deps driver && ./install.sh install driver --dry-run   # every Metal fix in one build
./install.sh uninstall mst                          # or: uninstall all
```

**Fixes for NullMoth's driver** (need [nullmoth 3.2](https://github.com/nullmoth/nvidia-macos-driver) installed
with its own installer first):

| component | what |
|---|---|
| `translator` | AIR->SPIR-V translator fixes (GL multisample fetches, texture units, tessellation); needs Rust |
| `metalfix` | Metal plugin fix (apps such as Messages crashed in `objc_getClassList`) |
| `gpuprefer` | run an app on the NVIDIA GPU (`--steam`: every installed Steam game) |
| `mst` | NVRMFB with the DisplayPort MST fix and the copy-path double buffer |
| `boost` | `BOOST=apps`: WindowServer no longer holds the GPU at full clocks |
| `driver` | every Metal plugin and translator fix of `tools/nvplugin` in one build, with `gpuprefer`'s library; replaces `translator` and `metalfix`; needs Rust |
| `rtd3` | status only; install it with `tools/nvrtd3/build32.sh` and `install32.sh` |

**OpenCore components** (change one OpenCore folder):

| component | what |
|---|---|
| `dblbuf` | boot-arg `nvfbdblbuf=2`, so `mst`'s double buffer is on from boot |
| `windowreserve` | `NVWindowReserve.efi` (only useful when OpenCore is started from systemd-boot) |
| `wakeprobe` | `NVWakeProbe.kext`, wake-panic diagnostics (Lilu plugin) |
| `gsp` | the from-scratch driver's tools and kexts; `--vbios FILE` generates NVBoot's firmware header from your card |

How it works:

- **Your scripts do the work.** The nullmoth fixes are installed by this repository's own scripts. Before writing
  anything, they check the exact nullmoth 3.2 build: the unpatched sources must rebuild the shipped binaries bit
  for bit. They keep the stock files, so `uninstall` puts them back.
- **Install from a second boot entry.** The `metalfix`, `mst`, `boost` and `driver` installs refuse to run unless the boot
  came through a test OpenCore entry (`nvtest=1` in the boot-args). `--any-boot` allows them anyway if you have no
  second entry. Uninstalling works from any boot.
- **Point it at nullmoth's package.** Nullmoth's unpacked package is read from `~/Downloads/nullmoth-3.2/x/pkgroot`;
  `--nullmoth-pkg DIR` changes that.
- **OpenCore changes are recorded.** The OpenCore components work like the P15 repository's installer: read-only
  discovery of the EFI partitions, a dated `config.plist` backup, a record in `nvidia-turing.json`, the old value
  of a boot-arg it replaced put back on uninstall, and every partition it mounted unmounted again.
- **Generated firmware stays local.** `tools/nvboot/nvfw_blobs.h` and `p15/` contain NVIDIA firmware generated from
  your own card. Git ignores them; do not commit them.

## 1. A from-scratch GSP-RM driver (compute)

It boots NVIDIA's GSP-RM firmware and drives the GPU through RM RPCs, with no NVIDIA macOS code at all.

Working: FWSEC-FRTS at boot, GSP-RM boot, copy-engine copies, VRAM through the driver's own GPU page tables, and
sm_75 compute kernels. Context load and teardown are clean. A kernel suite (big grids, shared memory, atomics,
fp32) passes. `nvgpud` (GPU service) and `libnvc` let normal-user apps allocate VRAM, copy and launch kernels
asynchronously with fences. Kernels are written in assembly (`kernels/*.s`) and assembled by `tools/sass.py`, whose
encodings come from Mesa's NAK compiler.

| path | what |
|---|---|
| `tools/nvprobe/` | NVProbe.kext: read-only probe (config space, PMC, PTOP engines, falcons, GSP preconditions); `NVFwsec.cpp` runs FWSEC-FRTS |
| `tools/nvboot/` | NVBoot.kext: boot stage 1 (FWSEC-FRTS on the GSP falcon, WPR2 up) and a root-only user client (BAR0, DMA) |
| `tools/nvgsp/` | `nvgsp` CLI (GSP-RM boot, experiments, tests) and `gsp_core.c`, the shared driver core |
| `tools/nvgpud/` | `nvgpud`: long-lived root GPU service (owns GSP-RM, channels, VRAM); `nvgpud_proto.h` = socket protocol |
| `tools/nvc/` | `libnvc`: client API for normal-user apps (`nvc.h`), `nvctest` end-to-end test |
| `tools/sass.py` | sm_75 SASS assembler (explicit or automatic scheduling) |
| `kernels/` | compute kernels in assembly |
| `tools/hwmap.py`, `tools/vbios.py` | decode NVProbe's properties; parse a VBIOS and extract FWSEC |
| `tools/nvinfo-linux.sh` | collect lspci/ACPI/VBIOS/dmesg under Linux |
| `docs/gsp-boot.md` | the working recipe: GSP-RM boot steps, the RPC API, channels, CE copy, compute |
| `docs/PLAN.md` | goals, milestones and history |

### Building

The sources need upstream checkouts that are not in this repository. `SOURCES.md` lists each one with its URL
and commit. Put them in `ref/` and `ext/` at the repository root:

- `ref/open-gpu-kernel-modules` (570.144): RM headers, `msgq.c`
- `ref/open-gpu-doc`: Turing register manuals and class headers
- `ref/linux-firmware` (`nvidia/tu1*`): GSP-RM firmware, booter and bootloaders, loaded at run time
- `ext/mesa` (`src/nouveau/compiler`): NAK, the reference for `sass.py`

`tools/nvboot/nvfw_blobs.h` is not included because it holds NVIDIA firmware. Generate it from your own card:
dump your VBIOS (`tools/nvinfo-linux.sh` under Linux), extract FWSEC with `tools/vbios.py`, then run
`python3 tools/nvboot/gen_fwblobs.py` from the repository root.

```bash
tools/nvgsp/build.sh                         # build/nvgsp/nvgsp (assembles kernels/*.s first)
tools/nvgpud/build.sh                        # nvgpud, libnvc.a, nvctest
tools/nvboot/build.sh; tools/nvprobe/build.sh
sudo build/nvgsp/nvgsp --dry-run             # allocate and lay out only, no falcon writes
sudo build/nvgsp/nvgsp                       # boot GSP-RM (once per power cycle; needs NVBoot's FRTS at boot)
sudo build/nvgsp/nvgsp --attach init suite   # kernel suite
```

NVBoot only runs with the boot-arg `nvboot=1`.

## 2. Fixes and add-ons for NullMoth's NVIDIA macOS driver

[NullMoth's driver](https://github.com/nullmoth/nvidia-macos-driver) (NVIDIA RM ported to XNU, NVK and a Metal
plugin) runs this GPU with Metal. These folders hold changes made for the P15 on top of releases 2.9 and 3.2:

| path | what |
|---|---|
| `tools/nvdpmst/` | NVRMFB.kext rebuilt with a DisplayPort MST fix (monitor behind a USB-C dock) and double-buffered scanout for the copy path (no tearing) |
| `tools/nvrtd3/` | runtime power-off of the T2000 (RTD3) and lazy plugin start; `acpi/SSDT-NVSBN.dsl` |
| `tools/nvmtl32/` | Metal plugin fix for 3.2 (apps such as Messages crashed in `objc_getClassList`) |
| `tools/nvplugin/` | builds, tests and installs the Metal plugin and translator with all fixes below (`plugin.series`, `translator.series` = the patch order) |
| `tools/nvffsurf/` | Firefox: no more black or old areas on a screen driven by the Intel GPU (its tiles were shown before the GPU had drawn them) |
| `tools/nvsurfin/` | WindowServer no longer uploads whole video frames again when BAR1 is full (laggy external monitor during video) |
| `tools/nvtex/` | textures: writes to mip levels, shadow compare, cube gather, LOD clamps, A8 and BGR5A1 formats |
| `tools/nvtess/` | compute stage-in: tessellation in MoltenVK games (Transport Fever 2) and in OpenGL |
| `tools/nvpass/` | drawing passes whose pipeline and pass do not have the same attachments |
| `tools/nvxsurf/` | iOS Simulator on the NVIDIA GPU: finished surfaces and partial redraws |
| `tools/nvdockpower/` | external monitor: one GPU copy per frame instead of three copies (CPU 7.6 -> 4.7 W; boot-arg `nvdockce=1`), without black flashes or stutter |
| `tools/nvaudioplug/` | P15AudioPlug.kext: hides the NVIDIA HDMI/DP sound outputs that have nothing plugged in (new, little tested) |
| `tools/nvdec264/` | H.264 hardware decoding with about a quarter of the CPU load |
| `tools/xlate/` | AIR-to-SPIR-V translator fixes: GL multisample fetches, texture units, tessellation (patches for 2.9 and 3.2; `build32-pub.sh` builds the 3.2 one from nullmoth's source) |
| `tools/gpuprefer/` | run an app (for example a Steam game) on the NVIDIA GPU instead of the Intel one |
| `tools/nvwindow/` | `NVWindowReserve.efi`: OpenCore driver that reserves the systemd-boot image pages behind `pmap_recycle_page` panics after wake |
| `tools/nvwakeprobe/` | Lilu probe for the NVRM wake panic: checks each page RM frees at wake for foreign mappings and records them |
| `tools/nvtest/` | a second OpenCore entry for driver experiments, with install and test scripts |
| `tools/nullmoth/` | install helpers and Metal/Vulkan probes |
| `tools/nvperf/`, `tools/nvboost/`, `tools/gpubench/`, `tools/linuxbench/` | clocks, boost policy and benchmarks |
| `tools/winenvk/` | Wine with DXVK on NVK |
| `tools/kcre/` | disassemble a kext inside a kernel collection, with its symbols (panic analysis) |
| `install.sh`, `tools/installer/` | the installer (see Installing) |

The `.patch` files for NullMoth's kexts and Metal plugin change NullMoth's code, so they are
under NullMoth's PolyForm Noncommercial 1.0.0 license and may only be used for noncommercial purposes. The
patches in `tools/xlate/patches` and the `translator-*.patch` files change NullMoth's translator and are LGPL-3.0-or-later. Each folder has a
`LICENSE.md` that says which files are which. NullMoth's source and packages are not included: download them
from NullMoth.

Comments that point to `HANDOFF.md` refer to the author's private work log, which is not published; dates in them
identify the entry.

## Licenses

This project's own code is MIT (`LICENSE`). Code derived from other projects keeps its license; see
`THIRD_PARTY_NOTICES.md` and the license texts in `LICENSES/`. No NVIDIA firmware, VBIOS images or Apple binaries
are included.
