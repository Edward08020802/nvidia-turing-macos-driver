# TU117 GSP-RM boot sequence (what our driver has to do)

Source: open-gpu-kernel-modules 570.144 (ref), the same GSP-RM version nouveau boots on this T2000.
Files: src/nvidia/src/kernel/gpu/gsp/arch/turing/kernel_gsp_tu102.c (kgspBootstrap_TU102, kgspCalculateFbLayout),
kernel_gsp_booter_tu102.c, kernel_gsp_falcon_tu102.c, kernel_gsp_frts_tu102.c, gsp/kernel_gsp_fwsec.c,
gpu/arch/turing/kern_gpu_tu102.c (GFW boot wait). Registers: src/common/inc/swref/published/turing/tu102/.

## 0. Preconditions (read-only checks; NVProbe reads these)
**P15 2026-11-07 (NVProbe v2, p15/hwmap-boot2.txt): all met** - GFW_BOOT 0x3ff (progress 0xff COMPLETED),
PLM bit 0 set, WPR2 HI 0 (not up), GSP CPUCTL 0x10 (halted), HWCFG2 0x7f7 (RISC-V present), RISC-V inactive.
- VBIOS devinit done: `NV_PGC6_AON_SECURE_SCRATCH_GROUP_05_PRIV_LEVEL_MASK` 0x118128 bit 0 = 1 (FWSEC lowered read
  protection), then `GROUP_05(0)` 0x118234 bits 7:0 = 0xFF (`GFW_BOOT_PROGRESS_COMPLETED`). RM waits up to 2.05 s
  (gpuWaitForGfwBootComplete_TU102), after waiting for the GSP falcon to halt.
- GSP falcon (0x110000) has a RISC-V core: `NV_PFALCON_FALCON_HWCFG2` (+0xf4) bit 10.
- WPR2 not up yet: `NV_PFB_PRI_MMU_WPR2_ADDR_HI` 0x1fa828 = 0 (kgspIsWpr2Up_TU102).

## 1. Build the FB layout in VRAM (kgspCalculateFbLayout_TU102)
From the top of 4 GiB VRAM down: VGA workspace, FRTS (firmware runtime security data, written by FWSEC), boot
binary (bootloader-570.144), GSP-RM ELF image (gsp-570.144.bin, radix3 page tables), GSP-RM WPR heap (1 MB aligned),
non-WPR heap. Fill the `GspFwWprMeta` struct (magic/revision, every offset/size) in sysmem; its address is the
Booter Load argument.

## 2. FWSEC-FRTS (kgspPrepareForFwsecFrts / kgspExecuteFwsec)
FWSEC is a signed falcon (HS) ucode **inside the VBIOS**: BIT token 0x70 -> falcon ucode table (pointers relative to
the 0xE0 expansion image) -> entry with ApplicationID 0x85 (FWSEC_PROD) -> FALCON_UCODE_DESC_V2/V3 + signatures +
image. RM patches its DMEM interface (DMEMMAPPER) with command FRTS + the FRTS region, picks the signature matching
the fuse version, resets the GSP falcon (kflcnReset) and runs it in HS mode on the GSP falcon. Result: WPR2/FRTS set up.
Tool: tools/vbios.py (needs the full VBIOS incl. the 0xE0 image -> vbios-nouveau.rom from Linux debugfs).
**P15 result (2026-11-07):** images 0x00 @0 (0xf000), EFI 0x03 @0xf000, **0xE0 @0x1fe00** (signature "NV", size from
NPDE), 0xE0 @0x2be00, 0x70 @0x4e600. Pointers >= image0 size are rebased: addr - 0xf000 + 0x1fe00 (nouveau
nvbios_addr). Falcon ucode table @0x1ff24: v1, 16 entries. **FWSEC_PROD = entry 9 (app 0x85, target 0x07), desc V2
@0x3ef54**: 40432 bytes stored = IMEM 39424 + DMEM 1008, entry 0. DMEM interface table @0xe0: v1, 2 entries -
id 4 = DMEMMAPPER @DMEM 0x360 ("DMAP" signature, where the FRTS command is patched), id 5 @0x344.
Extracted to p15/fwsec/fwsec-fwsec_prod-entry9.bin (desc + image). FWSEC_DBG = entry 8.

## 3. Reset GSP into RISC-V, mailbox args, scrubber
kflcnResetIntoRiscv; kgspProgramLibosBootArgsAddr (LibOS init args address into GSP mailbox regs); scrubber ucode
(nvdec/scrubber.bin) only if needed.

## 4. Booter Load (kgspExecuteBooterLoad)
booter_load-570.144.bin (tu116/gsp, signed HS falcon ucode) runs on **SEC2** (0x840000) with the WprMeta address:
it verifies and copies GSP-RM into WPR2, then starts the GSP RISC-V core.

## 5. Start and wait
Write `NV_PFALCON_FALCON_OS` = appVersion; check RISC-V active (`NV_FALCON2_GSP_BASE` 0x111000 + 0x240 bit 0);
link the status/message queues (shared sysmem ring, message_queue_cpu.c); wait for the GSP_INIT_DONE RPC.
After that everything (memory, channels, engines) is RPCs to GSP-RM.

## Firmware files (ref/linux-firmware, TU117 -> tu116/tu102 via WHENCE)
tu116/gsp/booter_load-570.144.bin, booter_unload-570.144.bin; tu102/gsp/bootloader-570.144.bin, gsp-570.144.bin;
FWSEC from the VBIOS.

## P15 result (2026-11-08): GSP-RM 570.144 boots from macOS
tools/nvgsp (userspace, NVBoot user client) implements steps 1 and 3-5; NVBoot.kext does step 2 at boot.
Booter Load: TU117 uses tu116/gsp/booter_load-570.144.bin, BOOT_DIRECT (TU10x is not boot-from-HS): nvfw bin hdr ->
hs header v2 {sig_prod_off 0x3c, size 0x10, patch_loc ptr, patch_sig ptr, meta off/size, num_sig ptr, hdr off/size}
-> load hdr {osCode 0+0x100, osData 0x8400+0x6200, 1 app: code 0x100+0x8300}; ONE 16-byte (AES) signature patched at
image 0x8600, so no fuse-version lookup. IMEM NS at 0 (tag 0), secure at 0x100 (tag 0x100), DMEM at 0, BOOTVEC 0,
mailbox0/1 = WprMeta PA; halts with mailbox0 0 on success.
GSP-RM's first event is a NOCAT record, then RUN_CPU_SEQUENCER (it reloads the GSP falcon itself and asks the CPU to
CORE_RESUME through SEC2: wait BSI_SECURE_SCRATCH_14 bit 26), then NOCAT x3, then GSP_INIT_DONE.
Empty SET_REGISTRY ({size 8, 0 entries}) and a mostly-zero GspSystemInfo (BARs, BDF, ids, oorArch 1) are accepted.

## After boot: RPC API (2026-11-08, nvgsp --attach)
SET_GUEST_SYSTEM_INFO (fn 1, rpc_set_guest_system_info_v03_00, vgx 0x29/0x0c) and GET_GSP_STATIC_INFO (fn 65, zeroed
GspStaticConfigInfo 0x678 B in, filled out) as kgspInitRm does. Objects: GSP_RM_ALLOC (fn 103: hClient, hParent,
hObject, hClass, status, paramsSize, flags, 4 reserved, params) and GSP_RM_CONTROL (fn 76: hClient, hObject, cmd,
status, paramsSize, flags, params); FREE (fn 10, NVOS00 {hRoot, hParent, hObject, status}). Flat (non-FINN) params
work for NV01_ROOT / NV01_DEVICE_0 / NV20_SUBDEVICE_0 and GPU_GET_NAME_STRING. Replies come back with the same
function number; events (>= 0x1000) can arrive in between and must be served (sequencer!).

## First channel + CE copy (2026-11-08, nvgsp --attach copy)
GSP-client channel recipe (CPU side does what kernel_channel.c / gpu_vaspace.c do for IS_GSP_CLIENT):
1. RM_ALLOC FERMI_VASPACE_A (index GPU_NEW) under the device.
2. Own the GMMU tables (ver2, 5 levels: PD3 bits 48:47 (0x20 B), PD2 46:38, PD1 37:29, PD0 28:21 dual 16 B, PT 20:12);
   NV90F1_CTRL_CMD_VASPACE_COPY_SERVER_RESERVED_PDES with levels 0..2 (phys, size, aperture GMMU_APERTURE_*, pageShift
   47/38/29) for the server range [4 GiB, 4.5 GiB). GSP-RM then uses our PD3 as the channel PDB.
3. NV2080_CTRL_CMD_CE_GET_FAULT_METHOD_BUFFER_SIZE -> sysmem method buffer.
4. Instance block 4 KiB + USERD 0x200 in VRAM (CPU-RM forces FBMEM for GSP clients), zeroed; RAMFC = inst+0 (0x200).
5. RM_ALLOC TURING_CHANNEL_GPFIFO_A with NV_CHANNEL_ALLOC_PARAMS {gpFifoOffset VA, entries, flags USERD index/page =
   chid, hVASpace, engineType, instanceMem/ramfcMem/userdMem (ADDR_FBMEM 2, UNCACHED 1), mthdbufMem (ADDR_SYSMEM 1),
   internalFlags PRIVILEGE_USER | notifier types NONE (1<<2 | 1<<4)}.
6. RM_ALLOC TURING_DMA_COPY_A {version 1, engineType}; NVA06F BIND {engineType}; NVA06F GPFIFO_SCHEDULE {bEnable 1};
   NVC36F GET_WORK_SUBMIT_TOKEN.
7. Submit: GPFIFO entry {VA lo & ~3, VA hi 7:0 | dwords << 10}, USERD GP_PUT (0x8c), doorbell = write the token to
   BAR0 0x810090 (TURING_USERMODE_A NOTIFY_CHANNEL_PENDING). Method header = 1<<29 | count<<16 | subch<<13 | mthd>>2.

## Compute (2026-11-08, nvgsp --attach compute)
GR needs: GR context buffer sizes from NV2080_CTRL_CMD_INTERNAL_STATIC_KGR_GET_CONTEXT_BUFFERS_INFO on GSP-RM's internal
client/subdevice (from GET_GSP_STATIC_INFO); nouveau's 8-buffer table (MAIN, PATCH local+init; BUNDLE_CB, PAGEPOOL,
ATTRIBUTE_CB, RTV_CB_GLOBAL global; FECS_EVENT, PRIV_ACCESS_MAP global+init, PAM nonmapped on golden); init buffers
must be ZERO-FILLED; promote = NV2080_CTRL_CMD_GPU_PROMOTE_CTX (physAttr 4) on our subdevice with hChanClient/hObject =
channel; mappings PRIV. Golden: privileged GR channel + promote(all) + TURING_A alloc, ONCE per GSP boot (re-init of
globals -> status 0x1f). Then per channel: promote (MAIN/PATCH init, globals VA only) + TURING_COMPUTE_A alloc.
Launch: SET_OBJECT 0xc5c0 (subch 1), SET_SHADER_LOCAL_MEMORY_A/B 0x790, NON_THROTTLED_A/B/C 0x2e4 (0, 0x8000, 0xff),
shared window 0x2a0 = 0xfe000000, local window 0x7b0 = 0xff000000, SEND_PCAS_A 0x2b4 = QMD VA >> 8,
SEND_SIGNALING_PCAS_B 0x2bc = 3. QMD v02_03 fields in nvgsp.c qmdBuild (version 3/2, PROGRAM_ADDRESS absolute,
CB0 addr/size/valid, REGISTER_COUNT_V, SM config smem min/max/target 3/17/3, RELEASE0 one-word semaphore).
MAIN size (2026-11-08 18:06, verified 18:12 with a new golden): RM's reported size is the image only. The buffer (and the promoted `size`) must be
ALIGN(size, 4 KiB) + 64 x 4 KiB for the per-subcontext (VEID) context headers (kgraphicsGetMainCtxBufferSize, nouveau
r535_gr_get_ctxbuf_info): 0x73d00 -> 0xb4000 on TU117. GSP-RM lays the context out by the promoted size, so the golden
must be captured with the same size its channels use. Alignment as nouveau: PA = page (2 MiB / 64 KiB / 4 KiB by size),
VA = page, ATTRIBUTE_CB VA = its size rounded up to a power of two (RM bSizeAligned).
Debug: `--attach grload` (SET_OBJECT only, no launch) + grDump (ENGINE_STATUS(0) 0x2640, PGRAPH_STATUS 0x400700,
ACTIVITY0-4 0x400380.., STATUS1 per-GPC 0x400604, FECS 0x409b00/04/0x409c18, FECS ctxsw mailboxes 0x409800+4i).
FECS_B NOCAT words are the FECS (then GPCCS) ctxsw mailboxes (mbox4 0x4276x = ucode, mbox14 0x1fb8 = device id).
nouveau r535 (gr.c/fifo.c, read 2026-11-08) for further comparison: golden = one zeroed 0x12000 instance allocation
(inst/USERD/method buffer at +0/+0x1000/+0x2000), privileged channel, chid = first reserved chid, promote(all), 3D
object, then free 3D object + channel; channel alloc: inst/USERD/RAMFC (0x200) addressSpace 2 cacheAttrib 1, method
buffer addressSpace 1 cacheAttrib 0, internalFlags PRIVILEGE ADMIN/USER + error notifiers NONE, no explicit TSG or
context share; then NVA06F BIND + GPFIFO_SCHEDULE. Normal channels skip UNRESTRICTED_PRIV_ACCESS_MAP.

## GPU service: nvgpud + libnvc (2026-11-08)
One root daemon owns GSP-RM (gsp.lock): boot if needed (state.txt from another boot), attach, golden, then one RM
client for its lifetime: compute channel + CE channel in one VA space (our page tables; pool 2048 PTs), host pool and
VRAM range allocators, VRAM at VA 0x2_0000_0000 + pa. Clients: Unix socket /var/run/nvgpud.sock (nvgpud_proto.h),
library tools/nvc. GSP events are drained every 1-10 ms between requests. Freeing the client on SIGTERM takes 0.02 s.
Protocol 2 (2026-11-09): every LAUNCH/COPY gets the next sequence number and starts with a host semaphore acquire
(NVC46F SEM_EXECUTE ACQ_CIRC_GEQ, 32-bit) on the previous submission's fence word; QMD RELEASE0 / the CE semaphore
write the sequence number to their channel's fence word, so completed = the later of the two words. Host buffers
are page-granular pool pages mapped into the client with task_for_pid + mach_vm_remap (root, SIP on, unsigned
client: works). nvcWrite/nvcRead of VRAM still go through the 4 MiB staging buffer.

## Kernels: tools/sass.py (2026-11-08)
sm_75 instruction = 128 bits (lo, hi qwords): opcode 0..11 (ALU: opcode 0..8 + form 9..11: 1 reg, 2 imm in src2
slot, 3 cbuf in src2 slot, 4 imm, 5 cbuf, 6/7 UR), guard pred 12..14 + not 15 (PT = 7), dst 16..23 (RZ = 255), src0
24..31, src1 32..39 / imm 32..63 / cbuf offset 38..53 + bank 54..58, src2 64..71, UR 6 bits (URZ = 63), control
105..108 stall, 109 yield, 110..112 write scoreboard, 113..115 read scoreboard (7 = none), 116..121 wait mask,
122..125 reuse. Branch offset = (target - (addr + 16)) / 4 in bits 34..81. Kernel params are in c[0x0] from 0x160
(nvgsp: out u64 at 0x160, n u32 at 0x168); c[0x0][0x28] = stack pointer.
Write kernels as kernels/<name>.s, add the name to tools/nvgsp/build.sh (C array kKernel<Name> in
build/nvgsp/kernels.h) and a grLaunch call. Syntax, control prefix and the supported instructions: the docstring of
tools/sass.py. `python3 -I tools/sass.py kernels/x.s` prints a listing with the decoded controls.
Verified on the T2000 (attach-asm1.txt): the explicit-control kernels and two auto-scheduled ones (incl. a predicated
EXIT for some threads and LEA/LEA.HI.X 64-bit addressing).
General launches (2026-11-08, attach-suite1.txt): QMD CTA_RASTER_WIDTH/HEIGHT/DEPTH 415:384/431:416/463:448 = grid,
CTA_THREAD_DIMENSION0-2 = block (1024 threads works), SHARED_MEMORY_SIZE 561:544 bytes, SM_CONFIG shared-mem codes
(KiB/4 + 1: min 8K = 3, max 64K = 17, target from the size), REGISTER_COUNT_V 656:648, BARRIER_COUNT 959:955.
Constant bank 0 (CUDA sm_7x layout): 0x0/0x4/0x8 ntid, 0xc/0x10/0x14 nctaid, 0x28 stack pointer, params from 0x160.
Verified: multi-CTA grids, LDS/STS + BAR.SYNC, RED/ATOMG on VRAM (read back via PRAMIN), LDG/FFMA/STG on sysmem.
Teardown: with the undersized MAIN, the first context load left GR busy (GPCs stuck QUIESCENT), so freeing the
compute object waited 1.0 s and the channel 4.0 s before GSP-RM force-removed it (Xid 45). Fixed by the MAIN size
(verified 2026-11-08, attach-asm4.txt: no FECS NOCATs, frees instant). rmFree waits 30 s; nvgsp frees object,
channel, client one by one. If a free times out, drain it with `--attach events`.
GPU TLBs: after changing page tables the GPU may use stale PDEs (Xid 31 at a freshly mapped 2 MiB region); nvgsp
invalidates after every ptMap via BAR0 0xb830a0/0xb830a4/0xb830b0 (NV_VIRTUAL_FUNCTION_PRIV_MMU_INVALIDATE_PDB/
UPPER_PDB/INVALIDATE: PDB = (pa >> 12) << 4 | 2 for sysmem, then 0x80000000 | 5 << 24 | 1, poll bit 31).
