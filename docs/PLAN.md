# NVIDIA Turing driver for macOS (P15 Gen 1 dGPU)

Goal: drive the P15's NVIDIA dGPU (Turing TU117/TU106/TU104: Quadro T1000/T2000/RTX 3000/4000/5000) from macOS.
macOS 26 has no NVIDIA driver of any generation, so unlike IrisXeAccel (Apple ICL driver + Gen11->Gen12 fixups)
there is nothing to translate: every layer is new. In Hybrid mode the panel is wired to the Intel iGPU, so the
dGPU can only be a compute/offload device (like a headless GPU), not the display.

## Sources for "all the hardware locations"
1. **NVIDIA open-gpu-doc** (ref/open-gpu-doc, MIT): register manuals for Turing (manuals/turing/tu104:
   dev_master, dev_top, dev_fifo, dev_pbdma, dev_mmu, dev_ram, dev_bus, dev_ce, ...) and the class headers
   (classes/3d/clc597.h TURING_A, classes/compute/clc5c0.h TURING_COMPUTE_A + QMD, dma-copy, host).
2. **NVIDIA open-gpu-kernel-modules** (MIT/GPL): full published register headers
   (src/common/inc/swref/published/turing/tu102/*) and the real init/boot code (GSP-RM boot on Turing).
3. **nouveau** (Linux, MIT): independent Turing implementation (devinit, falcon/ACR, GSP r535 path, channels).
4. **Windows driver (nvlddmkm.sys)**: cross-reference only, for whatever 1-3 do not cover (e.g. laptop power
   sequencing, OEM tables). It is a ~700 MB download; extract with 7-Zip, no install.
5. **This laptop**: lspci, ACPI tables (dGPU power methods), VBIOS - collected in Linux by tools/nvinfo-linux.sh.

## Milestones
- **M0 identify** (Linux): exact chip/device id, PCIe link, ACPI _ON/_OFF/_DSM, VBIOS dump. tools/nvinfo-linux.sh.
- **M1 visible in macOS**: macOS currently never enumerates the GPU (PEG0 bridge has no child). Drop
  -wegnoegpu; if still absent, power it on at boot from ACPI (SSDT calling the dGPU's _ON / Optimus _DSM).
  NVProbe (tools/nvprobe, read-only) then reads PMC_BOOT_0/42, PTOP_DEVICE_INFO, VRAM size.
- **M2 hardware map**: decode the engine list (PTOP), BARs, VRAM, falcons (SEC2, GSP, NVDEC, NVENC, CE), interrupt
  tree, using 1-3. Output: hwmap.md.
- **M3 boot**: Turing needs signed firmware. Path: GSP-RM firmware (gsp_tu10x, redistributable via linux-firmware)
  booted by the Booter/FWSEC flow as in open-gpu-kernel-modules / nouveau r535. Then RM RPCs for memory and
  channels. This is weeks of work and the main risk.
- **M4 first work**: a GPFIFO channel, a copy-engine copy, then a TURING_COMPUTE_A dispatch with a hand-written
  SASS kernel (shader binaries from Mesa NAK/nvdisasm-compatible encodings).
- **M5 Metal**: Metal needs a vendor driver bundle (MTLDevice/MTLCommandQueue implementation, AIR -> SASS shader
  compiler, IOAccelerator kernel side). Realistically person-years; a compute-only path (our own API or an OpenCL-like
  user client) is the achievable intermediate.

## Compute-driver roadmap (after M4, 2026-11-08)
1. **Dispatch** (done 2026-11-08): any grid/block/shared memory/barriers, CUDA-style constant bank 0, kernel suite.
2. **nvgpud, a long-lived GPU service** (v1 done 2026-11-08; userspace root daemon, no kext changes): attaches to
   GSP-RM once (or boots it), keeps client/VA space/compute + CE channels/golden alive, serves GSP events from a
   thread, real VA/VRAM allocators with free, fences (semaphore ring) so launches/copies can be queued, BAR1 for CPU
   access to VRAM (PRAMIN is ~1 MB/s). nvgsp's code becomes a library shared by nvgsp and nvgpud.
3. **libnvc, the app API** (v1 2026-11-08; v2 2026-11-09: async fences, nvcCopy, host buffers shared with the app)
   (non-root apps): device open, malloc (VRAM / host-visible sysmem), memcpy (CE), module load
   (sass.py output), launch(grid, block, smem, params), fence wait. Transport Mach messages; buffers shared as Mach
   memory entries so apps write them without copies.
4. **Kernel compiler front end**: today hand-written assembly. Short term a PTX subset -> sass.py; longer term Mesa's
   NAK (NIR -> sm_75 SASS, NVK's compiler) built on macOS (needs Rust + meson), fed from SPIR-V/OpenCL C via clang.
5. **Hardening**: completion interrupts instead of polling, RC/Xid events failing the affected launches, decoding
   GSP-RM logs, boot-time robustness.
6. **Higher-level API**: an OpenCL-like layer on libnvc; Metal stays out of reach (vendor bundle + AIR compiler).

## Status
- 2026-11-09 nvgpud protocol 2 verified: async launches/copies with fences (one global order across compute + copy
  channels via host semaphore acquires), host buffers mapped into apps (task_for_pid + mach_vm_remap), deferred
  frees, parked waits; nvctest ALL OK. Copy engine up to ~12 GB/s. Performance varies ~4-20x between runs: clocks
  next. Then: compiler front end (or NVK on nvgpud via nullmoth's nvrm backend, see memory/notes).
- 2026-11-08 nvgpud v1 + libnvc v1: root daemon owns GSP-RM (boots it if needed), one RM client with compute + CE
  channels, VRAM / host-pool allocators with free, socket API (/var/run/nvgpud.sock, root:staff 0660). nvctest as a
  normal user: 64x1024 grid, saxpy on 4M floats in VRAM bit-exact, shared mem + barrier, 65536-thread atomics, error
  paths, cleanup on disconnect - ALL OK. Saxpy reaches only 6.6 GB/s (clocks? not investigated). Next: async + shared
  memory API, compiler front end.
- 2026-11-08 general compute dispatch: GrKernel/grDispatch (grid, block, shared memory, barriers, params in c[0x0]
  from 0x160, ntid/nctaid at 0x0-0x14) + `--attach suite` (attach-suite1.txt): 16x1024 grid, shared memory +
  BAR.SYNC, RED/ATOMG on VRAM, fp32 saxpy over 100k elements bit-exact - ALL OK, no NOCATs. Roadmap above; next nvgpud.
- 2026-11-08 FECS errors + forced channel removal FIXED (attach-grload6/asm4.txt): MAIN with 64 subcontext headers and
  a golden captured that way -> no FECS NOCATs, GR idle after launches, instant frees; nvgsp now invalidates GPU TLBs
  after page-table updates. All kernels and CE/VRAM tests pass. Next: macOS compute API shape, long-lived GSP owner.
- 2026-11-08 FECS errors / slow free root-caused to the first context load: GPCs stay QUIESCENT, so GSP-RM can't save
  the context on free (1 s + 4 s, then Xid 45). Likely cause: MAIN promoted without the 64 per-subcontext headers
  (0x73d00 instead of 0xb4000). Fixed in nvgsp, plus nouveau's buffer alignments; needs a new golden (reboot) to verify.
- 2026-11-08 rerun with a 30 s FREE wait (p15/gsp/attach-asm2.txt): all kernels OK again; the client free returns
  result 0 after 5.01 s, with the same Xid 45 record sequence as run 1 -> GSP-RM waits ~5 s, then force-removes the
  compute channel. Buffers freed normally. Run 1's 7 buffers (ids 11-17) still leaked in NVBoot until reboot.
- 2026-11-08 tools/sass.py VERIFIED ON HARDWARE: sass.py-scheduled kernels (out[tid]=tid, out[i]=i*i+7 with a
  divergent EXIT) ran correctly (p15/gsp/attach-asm1.txt). Clean golden did not remove the FECS errors; freeing the
  client now needs > 5 s and a forced channel removal (Xid 45). Next: that teardown/FECS issue.
- 2026-11-08 tools/sass.py: sm_75 SASS assembler ported from Mesa NAK (ext/mesa), explicit or automatic scheduling;
  reproduces all hardware-verified words bit-exactly; kernels/*.s feed nvgsp.
- 2026-11-08 M4 DONE: TURING_COMPUTE_A kernels run from macOS: golden GR context + promoted ctx buffers, QMD v02_03,
  hand-encoded sm_75 kernel out[tid]=tid verified (p15/gsp/attach-compute5.txt). FECS NOCATs remain (non-fatal).
- 2026-11-08 M4: VRAM via GPU page tables works (1 MiB CE round trip sysmem->VRAM->sysmem, two submits on one
  channel); nvgsp has reusable context/VA/VRAM/channel helpers. Next: GR channel + TSG + ctx promote, compute dispatch.
- 2026-11-08 M4 FIRST WORK: copy-engine copy (16 KiB, semaphore) on our own GPFIFO channel via GSP-RM from
  macOS, verified (p15/gsp/attach-copy1.txt). Next: persistent context, VRAM allocator, BAR1, then compute.
- 2026-11-08 M4 started: nvgsp --attach talks to running GSP-RM: GET_GSP_STATIC_INFO (Quadro T2000, 4 GiB),
  RM_ALLOC client/device/subdevice + RM_CONTROL GPU_GET_NAME_STRING all OK. Next: VA space, memory, GPFIFO channel, CE copy.
- 2026-11-08 M3 GSP-RM BOOT DONE: tools/nvgsp (userspace, via NVBoot user client) boots GSP-RM 570.144 on the
  T2000: Booter Load ok, CPU sequencer ok, GSP_INIT_DONE result 0 (p15/gsp/nvgsp-run1.txt). Next: attach mode,
  GET_GSP_STATIC_INFO, then M4 (RM_ALLOC client/device/channel).
- 2026-11-07 M3 stage-1 WRITER built: tools/nvboot (NVBoot.kext) runs FWSEC-FRTS on the GSP falcon to bring up
  WPR2/FRTS, following kgspExecuteHsFalcon_TU102 (boot-with-loader). Embedded blobs tools/nvboot/nvfw_blobs.h
  (gen_fwblobs.py): FWSEC_PROD V2 (IMEM 39424 @0, sec base 0x400 size 38400; DMEM 1008 @0x9a00; iface @0xe0) +
  generic bootloader (gen_bootloader-570.144, start tag 0xfd, 512 B code). Writes only GSP window 0x110000 + FBIF
  TRANSCFG[4]; DMAs 2 phys-contig sysmem buffers (<4GB mask; VT-d not active, but via IODMACommand). Verifies VBIOS
  scratch 0x0e err==0 and WPR2_HI!=0. Installed on the stick, OFF unless boot-arg nvboot=1. Backup
  config.p15-before-nvboot.plist. NOT YET RUN.
- 2026-11-07 M3 step 0 + FWSEC: NVProbe v2 shows all GSP boot preconditions met (gsp-boot.md step 0). FWSEC_PROD found
  and extracted from vbios-nouveau.rom (desc V2, 40432 bytes, DMEMMAPPER at DMEM 0x360). Next: first GPU writes -
  load + run FWSEC-FRTS on the GSP falcon (needs FRTS region at top of VRAM, DMEMMAPPER patch, HS signature patch).
- 2026-11-07 M3 mapping: gsp-boot.md (boot steps 0-5 with registers). tools/vbios.py parses the VBIOS:
  vbios.rom (sysfs PCI ROM) has only images 0x00+0x03 -> no 0xE0 expansion image, so no FWSEC; falcon table ptr
  0xf124 (BIT token 0x70). tools/nvinfo-linux.sh now also saves nouveau's full shadow (vbios-nouveau.rom).
  NVProbe v2 (on the stick) also reads GFW_BOOT/PLM, WPR2 LO/HI, GSP + SEC2 falcon mailbox/OS/HWCFG2/CPUCTL, GSP RISC-V
  status. Open: PTOP DATA decode gives SEC2 pri 0x087000 but headers say NV_PSEC 0x840000 - check the decode.
- 2026-11-07 M3 sources fetched (ref): open-gpu-kernel-modules @570.144 (8ec351a; same RM version nouveau
  boots on this GPU). Turing GSP boot code: src/nvidia/src/kernel/gpu/gsp/arch/turing/kernel_gsp_{tu102,booter_tu102,
  falcon_tu102,frts_tu102,vbios_tu102}.c + gsp/kernel_gsp_fwsec.c, kernel_gsp_booter.c, message_queue_cpu.c. Full
  Turing register headers: src/common/inc/swref/published/turing/tu102/ (dev_falcon_v4, dev_gsp, dev_sec_pri, dev_fb,
  dev_riscv_pri, ...). linux-firmware @6d6bffb sparse (nvidia/tu102,tu116,tu117). TU117 uses (WHENCE links):
  tu116/gsp/booter_load-570.144.bin + booter_unload-570.144.bin, tu102/gsp/bootloader-570.144.bin,
  tu102/gsp/gsp-570.144.bin (28.5 MB, GSP-RM), tu117/gr/* (FECS/GPCCS), tu116/acr, sec2, nvdec/scrubber.
  FWSEC comes from the VBIOS (p15/vbios.rom).
- 2026-11-07 boot with NVProbe, no -wegnoegpu: macOS enumerates GFX0@0 (+ PEGA@0,1) under PEG0; Apple's generic
  IONDRVFramebuffer also attaches to GFX0. **M1 done.** tools/hwmap.py -> p15/hwmap-boot1.txt: BOOT_0
  0x167000a1 (TU117), VRAM 4096 MiB, PMC_ENABLE 0x40000101, BAR0 0xed000000, BAR1 0x40_00000000, BAR3 0x40_10000000.
  Engines: GRAPHICS pri 0x400000 runlist 0; LCE0-4 pri 0x104000 (runlists 0,0,8,9,10); NVDEC 0x830000 rl 1;
  SEC2 0x087000 rl 3; NVENC0 0x1c8000 rl 2; GSP 0x110000 (no runlist). **M2 started.**
- 2026-11-07 nvinfo (p15/): **Quadro T2000 Mobile, TU117GLM 10de:1fb8 rev a1** (BOOT_42 167000a1), sub 17aa:22b8,
  4 GB VRAM, VBIOS 90.17.41.00.40, BAR0 16M / BAR1 256M / BAR3 32M, PCIe 3.0 x16, ACPI \_SB.PCI0.PEG0.PEGP (+PEGA =
  HDMI audio 10de:10fa). Linux: powered ON (D0) at boot, nouveau boots it with **GSP-RM 570.144**
  (linux-firmware nvidia/tu117/gsp) -> the GSP path works on this exact GPU. dGPU power code: DSDT, SSDT6 PegSsdt,
  SSDT13 NvOptTbl (Optimus _DSM), SSDT14 SgPeg. No Darwin checks. Missing in macOS because WhateverGreen
  -wegnoegpu detaches it (PEG0 bridge left empty).
- 2026-11-07: open-gpu-doc fetched; NVProbe written and built (build/nvprobe/NVProbe.kext, not installed);
  tools/nvinfo-linux.sh on the ESP root. GPU not enumerated in macOS yet.

## 4G modem (WWAN) port - separate laptop project (started 2026-11-08)
Goal: the P15's built-in modem behind the SIM slot usable in macOS 26. Hardware: Intel XMM7560 = Fibocom
L860-GL-16 (LTE Cat 16), PCI 8086:7560 subsystem 1cf8:8601, class 0x0d4000, PXSX@0 under root port RP07 (0:28:6),
link x1 Gen2 up, no macOS driver. Source to port: Linux iosm (ref/linux-wwan, GPL-2.0, 11,964 lines).

**FCC lock: not a blocker.** Lenovo ships these FCC-locked (radio off until unlocked). Open, clean-room unlock
(diamondburned/wwan-unlock, MIT; xmm7360 fcc_unlock): AT `at+gtfcclockgen` -> challenge (u32); response =
first 4 bytes, as little-endian u32, of SHA-256(LE32(challenge) || 3d f8 c7 19), sent as a decimal
`at+gtfcclockver=<n>`, success = trailing 1; then `at+gtfcclockmodeunlock`. 3df8c719 = SHA-256("KHOIHGIUCCHHII")[0:4]
(Lenovo key, also in SMBIOS type 133). Verified against a published sample (challenge fc71aea3). Same scheme over
MBIM: Intel FCC service f85d46ef-ab26-4081-9868-4d183c0a3aec CID 1. Repeat after every modem power cycle.
Separate laptop-side gate: the BIOS module whitelist (fine: this is the factory module).

How iosm talks to the modem (iosm_ipc_pcie/mmio/imem/protocol):
- BAR0 = doorbells: write `data` to BAR0 + 0x10 + n*0x20 (IPC_WRITE_PTR_REG_0, channel stride 0x20); capture 0x08.
- BAR2 = scratchpad: 0x00 exec stage (RUN 0x600DF00D, BOOT 0xFEEDB007, PSI 0xFEEDBEEF, EBL 0xFEEDCAFE, CRASH
  0x8BADF00D, CD_READY 0xBADC0DED), 0x04 chip info (60 bytes), 0x40 ROM exit code, 0x54/0x5C PSI addr/size,
  0x60 IPC status (UNINIT 0, INIT 1, RUNNING 2, RECOVERY 3, ERROR 4), 0x64 context-info address (u64),
  0x6C/0x74 AP window base/end, 0xF0 CP version, 0xF4 CP capabilities (bit 8/9 UL/DL aggregation -> MUX
  AGGREGATION else MUX LITE, bit 21 UL flow credit; valid from version 0x100).
- One MSI vector. ACPI: only an optional _DSM (GUID bad01b75-22a8-4f48-8792-bdde9467747d, fn 3) for the
  D0L1.2/D3L2 sleep choice; nothing needed to start.
- Start in RUN stage: IPC status must be UNINIT -> doorbell IPC with INIT -> modem shows INIT -> write context
  info address (host DMA memory: message ring + per-pipe head/tail arrays) to 0x64, zero the AP window ->
  doorbell RUNNING -> modem RUNNING + MSI. In BOOT stage the modem wants firmware (Linux devlink flash path):
  out of scope unless the probe shows it.
- Pipes (TD rings of 64-bit buffer address + size/status): 0/1 IP data (MUX lite/aggregation, wwan0), 2/3 RPC,
  4/5 AT (wwan0at0), 8/9 AT (wwan0at1), 6/7 trace, 10/11 loopback, 12/13 MBIM (wwan0mbim0).

Design (same split as the NVIDIA stack: NVBoot + nvgsp/nvgpud):
1. **XMMProbe** (ran 2026-11-09): read-only kext. Modem in D0, link up, MSI capable; PCI command 0x0000 (memory
   decoding off) -> BAR2 not read in its default mode.
2. **XMMBoot** thin kext + **xmmctl** (built 2026-11-09, staged, needs a reboot): maps BAR0/BAR2, DMA buffers
   (IOBufferMemoryDescriptor, 64-bit, optionally contiguous / below 4 GiB), setEnables(mem, busmaster), MSI via
   IOInterruptEventSource + blocking wait; root-only user client, passive at boot. Ran 2026-11-09: `xmmctl info`
   -> exec stage RUN, IPC UNINIT, chip info 60 bytes, CP version 0x100, caps 0x1 = MUX LITE, no UL flow credit:
   exactly the state Linux iosm starts IPC from. The iosm IPC bring-up gets ported into xmmctl next.
3. **xmmd** root daemon (2026-11-12: bring-up + AT pipe 4/5 + pty + FCC unlock WORK, tools/xmmboot/xmmd.c; never send
   AT+CFUN=0, it dropped the modem off PCIe until reboot): port of iosm imem/protocol/protocol_ops/port/mux/mux_codec (+ task queue -> a thread)
   to userspace C; skip devlink/flash/coredump/trace/debugfs/uevent. Brings IPC to RUNNING, opens the AT and MBIM
   pipes, exposes them as Unix sockets (`xmmctl at` = a terminal for AT commands).
4. FCC unlock in xmmd (AT path above), then `AT+CFUN=1`, SIM/PIN, attach + PDP context with the APN (AT or MBIM).
5. Data: MUX lite session on pipes 0/1 <-> a utun interface (PF_SYSTEM utun control socket, root), IPv4 first, set
   address/route/DNS from the PDP context.
6. Later: power management (D3 on sleep), launchd service, a small menu-bar status (signal, operator).
