// NVBoot: first WRITE experiment for the P15's Turing dGPU (Quadro T2000, TU117). Stage 1 only: run FWSEC-FRTS on
// the GSP falcon to set up the WPR2/FRTS region, exactly as NVIDIA's open-gpu-kernel-modules 570.144 does on Turing
// (kgspPrepareForFwsecFrts/kgspExecuteFwsec -> kgspExecuteHsFalcon_TU102, boot-with-loader). This is the first time
// anything writes to the NVIDIA GPU; it writes only GSP-falcon registers (base 0x110000) + one FBIF TRANSCFG, and
// DMAs two small sysmem buffers the falcon reads. It does NOT touch the Intel GPU, the display, or VRAM directly.
// Success = FRTS error code 0 and WPR2_ADDR_HI != 0 (logged, and published for NVProbe/hwmap.py).
//
// OFF by default. Boot-arg nvboot=1 arms it; it matches only TU117 10de:1fb8 and only when WPR2 is not already up.
// Risk: a bad HS-falcon run can wedge the GPU until reboot/power-off (the machine + Intel display keep working).
//
// Sequence + registers: open-gpu-kernel-modules src/.../gsp/arch/turing + falcon/arch/turing, headers
// published/turing/tu102 (dev_falcon_v4, dev_fbif_v4, dev_sec_pri, dev_fb, dev_gc6_island_addendum, dev_disp).
// FWSEC image + the generic bootloader are embedded (tools/nvprobe/nvfw_blobs.h, from this card's own VBIOS).

#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODMACommand.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <IOKit/IOUserClient.h>
#include <libkern/c++/OSNumber.h>
#include <pexpert/pexpert.h>
#include "nvfw_blobs.h"

#define LOG(fmt, ...) IOLog("NVBoot: " fmt "\n", ##__VA_ARGS__)

namespace {

// GSP falcon window (NV_PGSP = 0x110000) and the absolute registers we touch.
const uint32_t kGspBase = 0x110000, kGspFbifBase = 0x110600, kGspFalconEngine = 0x1103c0;
const uint32_t kF_MAILBOX0 = 0x040, kF_RM = 0x084, kF_CPUCTL = 0x100, kF_BOOTVEC = 0x104, kF_HWCFG = 0x108;
const uint32_t kF_DMACTL = 0x10c, kF_CPUCTL_ALIAS = 0x130;
const uint32_t kF_IMEMC = 0x180, kF_IMEMD = 0x184, kF_IMEMT = 0x188, kF_DMEMC = 0x1c0, kF_DMEMD = 0x1c4;
const uint32_t kFBIF_TRANSCFG = 0x000, kFBIF_CTL = 0x024;
const uint32_t kWpr2Lo = 0x1fa824, kWpr2Hi = 0x1fa828, kVbiosScratch0e = 0x1400 + 0x0e * 4;
const uint32_t kGfwBoot = 0x118234, kVgaWorkspaceBase = 0x625f04, kLocalMemRange = 0x100ce0;
const uint32_t kBlkAlign = 256;

// FWSEC V2 descriptor = first 60 bytes of kFwsecProd (FALCON_UCODE_DESC_V2).
struct DescV2 {
  uint32_t hdr, stored, uncompressed, virtEntry, ifaceOff, imemPhysBase, imemLoadSize, imemVirtBase,
      imemSecBase, imemSecSize, dmemOffset, dmemPhysBase, dmemLoadSize, altImemLoadSize, altDmemLoadSize;
};
// FWSEC DMEM command interface (kernel_gsp_frts_tu102.c).
struct IfaceHdr { uint8_t version, headerSize, entrySize, entryCount; };
struct IfaceEntry { uint32_t id, dmemOffset; };
struct DmemMapperV3 {
  uint32_t signature, verSize, cmd_in_off, cmd_in_size, cmd_out_off, cmd_out_size, nvf_off, nvf_size,
      printfHdr, build_ts, ucode_sig, init_cmd, ucode_feature, cmd_mask0, cmd_mask1, multiTgtTbl;
};
struct ReadVbiosDesc { uint32_t version, size; uint64_t gfwImageOffset; uint32_t gfwImageSize, flags; };
struct FrtsRegionDesc { uint32_t version, size, frtsRegionOffset4K, frtsRegionSize, frtsRegionMediaType; };
struct FrtsCmd { ReadVbiosDesc readVbios; FrtsRegionDesc frts; };
// Generic falcon bootloader DMEM descriptor (RM_FLCN_BL_DMEM_DESC).
struct BlDmemDesc {
  uint32_t reserved[4], signature[4], ctxDma;
  uint32_t codeDmaBaseLo, codeDmaBaseHi, nonSecureCodeOff, nonSecureCodeSize, secureCodeOff, secureCodeSize,
      codeEntryPoint, dataDmaBaseLo, dataDmaBaseHi, dataSize, argc, argv;
};
#define IFACE_ID_DMEMMAPPER   4
#define DMEM_MAPPER_CMD_FRTS  0x15
#define FRTS_MEDIA_FB         2
#define FRTS_SIZE_1MB_IN_4K   0x100

inline uint32_t alignUp(uint32_t v, uint32_t a) { return (v + a - 1) & ~(a - 1); }

} // namespace

// DMA buffers handed to the nvgsp tool. They belong to the service, not to the user client: once GSP-RM runs it
// keeps DMAing into them, so closing the tool must never free them (only an explicit free does).
struct NVDmaBuf { IOBufferMemoryDescriptor *md; IODMACommand *dc; uint32_t pages; };
const uint32_t kMaxDmaBufs = 64;

class NVBoot : public IOService {
  OSDeclareDefaultStructors(NVBoot)
public:
  IOService *probe(IOService *provider, SInt32 *score) override;
  bool start(IOService *provider) override;
  void stop(IOService *provider) override;
  IOReturn newUserClient(task_t owningTask, void *securityID, UInt32 type, IOUserClient **handler) override;
  // Calls from NVBootUserClient (root only; see tools/nvgsp).
  bool mmioOk(uint64_t off) { return fMmio && (off & 3) == 0 && off + 4 <= fMmioLen; }
  uint32_t ucRd(uint32_t off) { return rd(off); }
  void ucWr(uint32_t off, uint32_t v) { wr(off, v); }
  uint32_t cfgRd(uint32_t off) { return fPci->configRead32((UInt8)off); }
  IOReturn dmaAlloc(uint64_t size, uint64_t flags, uint64_t *id, uint64_t *pages);
  IOReturn dmaPage(uint64_t id, uint64_t index, uint64_t *phys);
  IOReturn dmaFree(uint64_t id);
  IOMemoryDescriptor *dmaMd(uint32_t id) { return (id < kMaxDmaBufs && fBufs[id].md) ? fBufs[id].md : nullptr; }
  IOLock *fLock = nullptr;
private:
  IOPCIDevice *fPci = nullptr;
  IOMemoryMap *fMap = nullptr;
  uint64_t fMmioLen = 0;
  NVDmaBuf fBufs[kMaxDmaBufs] = {};
  volatile uint8_t *fMmio = nullptr;
  uint32_t rd(uint32_t off) { return *reinterpret_cast<volatile uint32_t *>(fMmio + off); }
  void wr(uint32_t off, uint32_t v) { *reinterpret_cast<volatile uint32_t *>(fMmio + off) = v; }
  void dmemCopyTo(uint32_t dst, const uint8_t *src, uint32_t sizeBytes);
  void imemCopyTo(uint32_t dst, const uint8_t *src, uint32_t sizeBytes, bool secure, uint32_t tag);
  uint64_t physOf(IOBufferMemoryDescriptor *md);
  bool runFwsecFrts(IOPCIDevice *pci, uint64_t fbSize);
};

OSDefineMetaClassAndStructors(NVBoot, IOService)

// Copy to DMEM via port 0 (s_dmemCopyTo_TU102): DMEMC = addr | AINCW(bit24), then stream words to DMEMD.
void NVBoot::dmemCopyTo(uint32_t dst, const uint8_t *src, uint32_t sizeBytes) {
  const uint32_t *w = reinterpret_cast<const uint32_t *>(src);
  wr(kGspBase + kF_DMEMC, (dst & 0xfffc) | (1u << 24));
  for (uint32_t i = 0; i < (sizeBytes >> 2); i++) wr(kGspBase + kF_DMEMD, w[i]);
}

// Copy to IMEM via port 0 (s_imemCopyTo_TU102): IMEMC = addr | AINCW | SECURE; tag each 256-byte block via IMEMT.
void NVBoot::imemCopyTo(uint32_t dst, const uint8_t *src, uint32_t sizeBytes, bool secure, uint32_t tag) {
  const uint32_t *w = reinterpret_cast<const uint32_t *>(src);
  wr(kGspBase + kF_IMEMC, (dst & 0xff00) | (1u << 24) | ((secure ? 1u : 0u) << 28));
  uint32_t t = tag >> 8;
  for (uint32_t i = 0; i < (sizeBytes >> 2); i++) {
    if ((i & 0x3f) == 0) { wr(kGspBase + kF_IMEMT, t & 0xffff); t++; }  // 64 words = one 256-byte block
    wr(kGspBase + kF_IMEMD, w[i]);
  }
}

uint64_t NVBoot::physOf(IOBufferMemoryDescriptor *md) {
  IODMACommand *dc = IODMACommand::withSpecification(kIODMACommandOutputHost64, 64, 0, IODMACommand::kMapped, 0, 1);
  if (!dc) return 0;
  uint64_t pa = 0;
  if (dc->setMemoryDescriptor(md) == kIOReturnSuccess) {
    UInt64 off = 0; IODMACommand::Segment64 seg; UInt32 n = 1;
    if (dc->gen64IOVMSegments(&off, &seg, &n) == kIOReturnSuccess && n == 1) pa = seg.fIOVMAddr;
    dc->clearMemoryDescriptor();
  }
  dc->release();
  return pa;
}

IOService *NVBoot::probe(IOService *provider, SInt32 *score) {
  uint32_t on = 0;
  PE_parse_boot_argn("nvboot", &on, sizeof(on));
  if (on != 1) return nullptr;
  IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider);
  if (!pci) return nullptr;
  if (pci->configRead16(kIOPCIConfigVendorID) != 0x10de ||
      pci->configRead16(kIOPCIConfigDeviceID) != 0x1fb8) {
    LOG("not the TU117 T2000 (10de:1fb8), ignoring");
    return nullptr;
  }
  return IOService::probe(provider, score);
}

bool NVBoot::runFwsecFrts(IOPCIDevice *pci, uint64_t fbSize) {
  const DescV2 *d = reinterpret_cast<const DescV2 *>(kFwsecProd);
  const uint8_t *image = kFwsecProd + 60;
  if (60u + d->stored > sizeof(kFwsecProd)) { LOG("fwsec blob too small"); return false; }

  // FB layout (kgspCalculateFbLayout_TU102), FRTS slice only: FRTS just below the VGA workspace near the top of FB.
  uint64_t vgaOff;
  uint32_t vga = rd(kVgaWorkspaceBase);
  if ((vga >> 3) & 1) vgaOff = (uint64_t)(vga >> 8) << 16; else vgaOff = fbSize - 0x100000;
  if (vgaOff < fbSize - 0x100000) vgaOff = fbSize - 0x20000;  // clamp to VBIOS_WORKSPACE_SIZE at end of FB
  uint64_t wprEnd = vgaOff & ~0x1ffffULL;                     // 128 KB aligned (no WPR end margin for stage 1)
  uint32_t frtsSize = FRTS_SIZE_1MB_IN_4K * 0x1000;
  uint64_t frtsOffset = wprEnd - frtsSize;
  LOG("fb 0x%llx vgaOff 0x%llx frtsOffset 0x%llx size 0x%x", fbSize, vgaOff, frtsOffset, frtsSize);

  // Two sysmem buffers the HS falcon DMAs: code = IMEM image, data = DMEM image (with the FRTS command patched in).
  uint32_t codeAligned = alignUp(d->imemLoadSize, kBlkAlign);
  uint32_t dataAligned = alignUp(d->dmemLoadSize, kBlkAlign);
  IOBufferMemoryDescriptor *codeMd = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
      kernel_task, kIODirectionOut | kIOMemoryPhysicallyContiguous, codeAligned, 0x00000000ffffff00ULL);
  IOBufferMemoryDescriptor *dataMd = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
      kernel_task, kIODirectionOut | kIOMemoryPhysicallyContiguous, dataAligned, 0x00000000ffffff00ULL);
  if (!codeMd || !dataMd) { LOG("buffer alloc failed"); if (codeMd) codeMd->release(); if (dataMd) dataMd->release(); return false; }
  codeMd->prepare(); dataMd->prepare();
  uint8_t *code = reinterpret_cast<uint8_t *>(codeMd->getBytesNoCopy());
  uint8_t *data = reinterpret_cast<uint8_t *>(dataMd->getBytesNoCopy());
  memset(code, 0, codeAligned); memset(data, 0, dataAligned);
  memcpy(code + d->imemPhysBase, image, d->imemLoadSize);
  memcpy(data + d->dmemPhysBase, image + d->dmemOffset, d->dmemLoadSize);

  // Patch the FRTS command into the DMEM interface table (s_vbiosPatchInterfaceData).
  if (d->ifaceOff + sizeof(IfaceHdr) > d->dmemLoadSize) { LOG("iface off oob"); goto fail; }
  {
    IfaceHdr *ih = reinterpret_cast<IfaceHdr *>(data + d->ifaceOff);
    DmemMapperV3 *mapper = nullptr;
    uint32_t cur = d->ifaceOff + sizeof(IfaceHdr);
    for (uint32_t i = 0; i < ih->entryCount && cur + sizeof(IfaceEntry) <= d->dmemLoadSize; i++, cur += sizeof(IfaceEntry)) {
      IfaceEntry *e = reinterpret_cast<IfaceEntry *>(data + cur);
      if (e->id == IFACE_ID_DMEMMAPPER && e->dmemOffset + sizeof(DmemMapperV3) <= d->dmemLoadSize)
        mapper = reinterpret_cast<DmemMapperV3 *>(data + e->dmemOffset);
    }
    if (!mapper) { LOG("no DMEMMAPPER interface entry"); goto fail; }
    FrtsCmd cmd; memset(&cmd, 0, sizeof(cmd));
    cmd.readVbios.version = 1; cmd.readVbios.size = sizeof(cmd.readVbios); cmd.readVbios.flags = 2;
    cmd.frts.version = 1; cmd.frts.size = sizeof(cmd.frts);
    cmd.frts.frtsRegionOffset4K = (uint32_t)(frtsOffset >> 12);
    cmd.frts.frtsRegionSize = FRTS_SIZE_1MB_IN_4K;
    cmd.frts.frtsRegionMediaType = FRTS_MEDIA_FB;
    mapper->init_cmd = DMEM_MAPPER_CMD_FRTS;
    if (mapper->cmd_in_off + sizeof(cmd) > d->dmemLoadSize) { LOG("cmd buf oob"); goto fail; }
    memcpy(data + mapper->cmd_in_off, &cmd, sizeof(cmd));
  }

  // Reset the GSP falcon (kgspResetHw_TU102): FALCON_ENGINE RESET true then false, with propagation reads.
  wr(kGspFalconEngine, 1);
  for (int i = 0; i < 10; i++) (void)rd(kGspFalconEngine);
  wr(kGspFalconEngine, 0);
  for (int i = 0; i < 10; i++) (void)rd(kGspFalconEngine);
  for (int i = 0; i < 100000; i++) { if (((rd(kGspBase + kF_DMACTL) >> 1) & 3) == 0) break; IODelay(2); }
  wr(kGspBase + kF_RM, pci->configRead32(0));

  // Boot-with-loader prep (s_prepareHsFalconWithLoader): descriptor at DMEM 0, bootloader at top of IMEM.
  {
    uint64_t codePA = physOf(codeMd), dataPA = physOf(dataMd);
    if (!codePA || !dataPA) { LOG("no phys addr for falcon DMA"); goto fail; }

    BlDmemDesc bl; memset(&bl, 0, sizeof(bl));
    bl.ctxDma = 4;  // PHYS_SYS_NCOH
    // RM_FLCN_U64_PACK stores the FULL physical byte address split into low/high 32-bit halves (not >>8).
    bl.codeDmaBaseLo = (uint32_t)codePA; bl.codeDmaBaseHi = (uint32_t)(codePA >> 32);
    bl.nonSecureCodeOff = d->imemPhysBase;
    bl.nonSecureCodeSize = d->imemLoadSize - d->imemSecSize;
    bl.secureCodeOff = d->imemSecBase - d->imemVirtBase + d->imemPhysBase;
    bl.secureCodeSize = alignUp(d->imemSecSize, kBlkAlign);
    bl.dataDmaBaseLo = (uint32_t)dataPA; bl.dataDmaBaseHi = (uint32_t)(dataPA >> 32);
    bl.dataSize = d->dmemLoadSize;

    uint32_t t = rd(kGspFbifBase + kFBIF_TRANSCFG + 4 * bl.ctxDma);
    t = (t & ~0x3u) | 1;          // TARGET = COHERENT_SYSMEM
    t = (t & ~0x4u) | (1u << 2);  // MEM_TYPE = PHYSICAL
    wr(kGspFbifBase + kFBIF_TRANSCFG + 4 * bl.ctxDma, t);
    wr(kGspFbifBase + kFBIF_CTL, rd(kGspFbifBase + kFBIF_CTL) | (1u << 7));  // ALLOW_PHYS_NO_CTX
    wr(kGspBase + kF_DMACTL, 0);

    dmemCopyTo(0, reinterpret_cast<const uint8_t *>(&bl), sizeof(bl));
    uint32_t imemSizeBlk = rd(kGspBase + kF_HWCFG) & 0x1ff;
    uint32_t blSizeBlk = sizeof(kGenBlCode) / kBlkAlign;
    uint32_t virtAddr = kGenBlStartTag << 8;
    imemCopyTo((imemSizeBlk - blSizeBlk) << 8, kGenBlCode, sizeof(kGenBlCode), false, virtAddr);
    wr(kGspBase + kF_BOOTVEC, virtAddr);

    // Start the CPU (kflcnStartCpu_TU102) and wait for halt.
    uint32_t cpuctl = rd(kGspBase + kF_CPUCTL);
    if ((cpuctl >> 6) & 1) wr(kGspBase + kF_CPUCTL_ALIAS, 1u << 1); else wr(kGspBase + kF_CPUCTL, 1u << 1);
    bool halted = false;
    for (int i = 0; i < 1000000; i++) { if ((rd(kGspBase + kF_CPUCTL) >> 4) & 1) { halted = true; break; } IODelay(2); }
    LOG("fwsec cpu %s, mailbox0 0x%08x", halted ? "halted" : "TIMEOUT", rd(kGspBase + kF_MAILBOX0));

    uint32_t errCode = (rd(kVbiosScratch0e) >> 16) & 0xffff;
    uint32_t wpr2Hi = (rd(kWpr2Hi) >> 4) & 0x0fffffff;
    uint32_t wpr2Lo = (rd(kWpr2Lo) >> 4) & 0x0fffffff;
    uint32_t expectLo = (uint32_t)(frtsOffset >> 12);
    LOG("FRTS err 0x%x, WPR2 lo 0x%x hi 0x%x (expect lo 0x%x)", errCode, wpr2Lo, wpr2Hi, expectLo);
    bool ok = halted && errCode == 0 && wpr2Hi != 0;
    LOG("FWSEC-FRTS %s", ok ? "SUCCEEDED - WPR2 is up" : "did not set up WPR2");
    setProperty("nvboot-frts-err", errCode, 32);
    setProperty("nvboot-wpr2-hi", wpr2Hi, 32);
    setProperty("nvboot-wpr2-lo", wpr2Lo, 32);
    setProperty("nvboot-halted", halted);
    setProperty("nvboot-mailbox0", rd(kGspBase + kF_MAILBOX0), 32);
    setProperty("nvboot-cpuctl", rd(kGspBase + kF_CPUCTL), 32);
    setProperty("nvboot-codepa", codePA, 64);
    setProperty("nvboot-ok", ok);
    codeMd->complete(); dataMd->complete(); codeMd->release(); dataMd->release();
    return ok;
  }
fail:
  codeMd->complete(); dataMd->complete(); codeMd->release(); dataMd->release();
  return false;
}

bool NVBoot::start(IOService *provider) {
  if (!IOService::start(provider)) return false;
  IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider);
  if (!pci) return false;
  LOG("start: arming FWSEC-FRTS (first write to the NVIDIA GPU)");
  pci->setMemoryEnable(true);
  pci->setBusMasterEnable(true);
  IOMemoryMap *map = pci->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0);
  if (!map) { LOG("BAR0 map failed"); return true; }
  fMmio = reinterpret_cast<volatile uint8_t *>(map->getVirtualAddress());
  if (!fMmio || map->getLength() < 0x1000000) { LOG("BAR0 too small"); map->release(); return true; }

  uint32_t boot0 = rd(0), gfw = rd(kGfwBoot) & 0xff, wpr2Hi = (rd(kWpr2Hi) >> 4) & 0x0fffffff;
  LOG("BOOT_0 0x%08x GFW 0x%02x WPR2_HI 0x%x", boot0, gfw, wpr2Hi);
  if (boot0 == 0xffffffff) LOG("GPU not responding; aborting");
  else if (gfw != 0xff) LOG("VBIOS GFW boot not complete; aborting");
  else if (wpr2Hi != 0) LOG("WPR2 already up; nothing to do");
  else {
    uint32_t lmr = rd(kLocalMemRange);
    uint64_t fbSize = (uint64_t)((lmr >> 4) & 0x3f) << (((lmr) & 0xf) + 20);
    runFwsecFrts(pci, fbSize);
  }
  // Keep BAR0 mapped for the user client (stage 2 = tools/nvgsp, GSP-RM boot from userspace).
  fPci = pci; fMap = map; fMmioLen = map->getLength();
  fLock = IOLockAlloc();
  registerService();
  LOG("done; user client ready");
  return true;
}

void NVBoot::stop(IOService *provider) {
  // Buffers are deliberately not freed here: the GPU may still be DMAing into them.
  if (fMap) { fMap->release(); fMap = nullptr; fMmio = nullptr; }
  IOService::stop(provider);
}

// flags bit0 = physically contiguous, bit1 = below 4 GiB.
IOReturn NVBoot::dmaAlloc(uint64_t size, uint64_t flags, uint64_t *id, uint64_t *pages) {
  if (size == 0 || size > (256ULL << 20)) return kIOReturnBadArgument;
  size = (size + 0xfff) & ~0xfffULL;
  uint32_t slot = kMaxDmaBufs;
  for (uint32_t i = 0; i < kMaxDmaBufs; i++) if (!fBufs[i].md) { slot = i; break; }
  if (slot == kMaxDmaBufs) return kIOReturnNoResources;
  IOOptionBits opt = kIODirectionInOut | ((flags & 1) ? kIOMemoryPhysicallyContiguous : 0);
  uint64_t mask = (flags & 2) ? 0x00000000fffff000ULL : 0x0000fffffffff000ULL;
  IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task, opt, size, mask);
  if (!md) return kIOReturnNoMemory;
  if (md->prepare() != kIOReturnSuccess) { md->release(); return kIOReturnNoMemory; }
  memset(md->getBytesNoCopy(), 0, size);
  // One segment per 4 KiB page so dmaPage(index) is a direct lookup.
  IODMACommand *dc = IODMACommand::withSpecification(kIODMACommandOutputHost64, 64, 0x1000, IODMACommand::kMapped, 0, 1);
  if (!dc || dc->setMemoryDescriptor(md) != kIOReturnSuccess) {
    if (dc) dc->release();
    md->complete(); md->release(); return kIOReturnNoMemory;
  }
  fBufs[slot] = {md, dc, (uint32_t)(size >> 12)};
  *id = slot; *pages = size >> 12;
  return kIOReturnSuccess;
}

IOReturn NVBoot::dmaPage(uint64_t id, uint64_t index, uint64_t *phys) {
  if (id >= kMaxDmaBufs || !fBufs[id].md || index >= fBufs[id].pages) return kIOReturnBadArgument;
  UInt64 off = index << 12; IODMACommand::Segment64 seg; UInt32 n = 1;
  if (fBufs[id].dc->gen64IOVMSegments(&off, &seg, &n) != kIOReturnSuccess || n != 1) return kIOReturnError;
  *phys = seg.fIOVMAddr;
  return kIOReturnSuccess;
}

IOReturn NVBoot::dmaFree(uint64_t id) {
  if (id >= kMaxDmaBufs || !fBufs[id].md) return kIOReturnBadArgument;
  fBufs[id].dc->clearMemoryDescriptor(); fBufs[id].dc->release();
  fBufs[id].md->complete(); fBufs[id].md->release();
  fBufs[id] = {};
  return kIOReturnSuccess;
}

// ---- NVBootUserClient: selectors 0 rd32(off) 1 wr32(off,val) 2 alloc(size,flags)->(id,pages)
//      3 page(id,index)->phys 4 cfgRd32(off) 5 free(id); clientMemoryForType(id) maps buffer id.
class NVBootUserClient : public IOUserClient {
  OSDeclareDefaultStructors(NVBootUserClient)
public:
  bool initWithTask(task_t owningTask, void *securityID, UInt32 type) override;
  bool start(IOService *provider) override;
  IOReturn clientClose() override { terminate(); return kIOReturnSuccess; }
  IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args, IOExternalMethodDispatch *dispatch,
                          OSObject *target, void *reference) override;
  IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) override;
private:
  NVBoot *fOwner = nullptr;
};

OSDefineMetaClassAndStructors(NVBootUserClient, IOUserClient)

IOReturn NVBoot::newUserClient(task_t owningTask, void *securityID, UInt32 type, IOUserClient **handler) {
  NVBootUserClient *uc = OSTypeAlloc(NVBootUserClient);
  if (!uc) return kIOReturnNoMemory;
  if (!uc->initWithTask(owningTask, securityID, type)) { uc->release(); return kIOReturnNotPrivileged; }
  if (!uc->attach(this) || !uc->start(this)) { uc->detach(this); uc->release(); return kIOReturnError; }
  *handler = uc;
  return kIOReturnSuccess;
}

bool NVBootUserClient::initWithTask(task_t owningTask, void *securityID, UInt32 type) {
  if (clientHasPrivilege(securityID, kIOClientPrivilegeAdministrator) != kIOReturnSuccess) return false;
  return IOUserClient::initWithTask(owningTask, securityID, type);
}

bool NVBootUserClient::start(IOService *provider) {
  fOwner = OSDynamicCast(NVBoot, provider);
  return fOwner && IOUserClient::start(provider);
}

IOReturn NVBootUserClient::externalMethod(uint32_t selector, IOExternalMethodArguments *a,
                                          IOExternalMethodDispatch *, OSObject *, void *) {
  const uint64_t *in = a->scalarInput; uint64_t *out = a->scalarOutput;
  IOReturn r = kIOReturnSuccess;
  IOLockLock(fOwner->fLock);
  switch (selector) {
  case 0:
    if (a->scalarInputCount != 1 || a->scalarOutputCount != 1 || !fOwner->mmioOk(in[0])) { r = kIOReturnBadArgument; break; }
    out[0] = fOwner->ucRd((uint32_t)in[0]); break;
  case 1:
    if (a->scalarInputCount != 2 || !fOwner->mmioOk(in[0])) { r = kIOReturnBadArgument; break; }
    fOwner->ucWr((uint32_t)in[0], (uint32_t)in[1]); break;
  case 2:
    if (a->scalarInputCount != 2 || a->scalarOutputCount != 2) { r = kIOReturnBadArgument; break; }
    r = fOwner->dmaAlloc(in[0], in[1], &out[0], &out[1]); break;
  case 3:
    if (a->scalarInputCount != 2 || a->scalarOutputCount != 1) { r = kIOReturnBadArgument; break; }
    r = fOwner->dmaPage(in[0], in[1], &out[0]); break;
  case 4:
    if (a->scalarInputCount != 1 || a->scalarOutputCount != 1 || in[0] > 0xffc || (in[0] & 3)) { r = kIOReturnBadArgument; break; }
    out[0] = fOwner->cfgRd((uint32_t)in[0]); break;
  case 5:
    if (a->scalarInputCount != 1) { r = kIOReturnBadArgument; break; }
    r = fOwner->dmaFree(in[0]); break;
  default: r = kIOReturnUnsupported;
  }
  IOLockUnlock(fOwner->fLock);
  return r;
}

IOReturn NVBootUserClient::clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) {
  IOMemoryDescriptor *md = fOwner->dmaMd(type);
  if (!md) return kIOReturnBadArgument;
  md->retain(); *memory = md; *options = 0;
  return kIOReturnSuccess;
}
