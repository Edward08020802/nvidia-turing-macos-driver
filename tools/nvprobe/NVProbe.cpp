// NVProbe: first experiment for the P15's NVIDIA Turing dGPU (Quadro T1000/T2000/RTX 3000-5000) on macOS.
//
// A passive, read-only probe loaded by OpenCore. It matches any NVIDIA PCI function in its own IOMatchCategory,
// keeps only the display-class function (VGA/3D), reads PCI config space and a fixed list of BAR0 (NV_PMC..)
// registers, logs them (kernel log, prefix "NVProbe:") and publishes them as properties on its own registry entry
// (`ioreg -r -c NVProbe -l -w0`). It never writes MMIO, never opens the device and never changes its power state.
//
// Boot-arg nvprobe=0 disables it. Register addresses: NVIDIA open-gpu-doc manuals/turing/tu104 (dev_master,
// dev_top, dev_bus, dev_nv_xve3g_fn0) under ref/open-gpu-doc; PTIMER and the VRAM range from nouveau
// (nvkm/subdev/timer/nv04.c, nvkm/subdev/fb/ram{gp100}.c), which the open-gpu-doc subset does not include.

#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSString.h>
#include <pexpert/pexpert.h>

#define LOG(fmt, ...) IOLog("NVProbe: " fmt "\n", ##__VA_ARGS__)

class NVProbe : public IOService {
  OSDeclareDefaultStructors(NVProbe)
public:
  IOService *probe(IOService *provider, SInt32 *score) override;
  bool start(IOService *provider) override;
  void stop(IOService *provider) override;
private:
  void readConfig(IOPCIDevice *pci, OSDictionary *out);
  void readMmio(volatile uint8_t *mmio, uint64_t len, OSDictionary *out);
};

OSDefineMetaClassAndStructors(NVProbe, IOService)

namespace {

struct Reg { uint32_t off; const char *name; };

const Reg kRegs[] = {
  {0x000000, "PMC_BOOT_0"},        // architecture 28:24 (0x16 = Turing), implementation 23:20
  {0x000a00, "PMC_BOOT_42"},       // same fields; the chip id nvidia.ko/nouveau use on Turing+
  {0x000200, "PMC_ENABLE"},        // engine enables left by the VBIOS/firmware
  {0x000100, "PMC_INTR_0"},
  {0x000140, "PMC_INTR_EN_0"},
  {0x001700, "PBUS_BAR0_WINDOW"},  // 64 KB window into VRAM at BAR0+0x700000
  {0x009400, "PTIMER_TIME_0"},     // ns timer low (nouveau)
  {0x009410, "PTIMER_TIME_1"},     // ns timer high
  {0x100ce0, "PFB_LOCAL_MEMORY_RANGE"}, // VRAM size: mag 9:4 << scale 3:0 (nouveau gp100 ram)
  {0x088000, "PCFG_ID"},           // PCI config mirror (NV_PCFG): vendor/device as seen from BAR0
  {0x088004, "PCFG_CMD"},
  // GSP boot state (open-gpu-kernel-modules published/turing/tu102): what the VBIOS/FWSEC left behind.
  {0x118234, "GFW_BOOT"},          // NV_PGC6_AON_SECURE_SCRATCH_GROUP_05(0): progress 7:0, 0xff = VBIOS boot done
  {0x118128, "GFW_BOOT_PLM"},      // ..._GROUP_05_PRIV_LEVEL_MASK: bit 0 set once FWSEC lowered read protection
  {0x1fa824, "WPR2_ADDR_LO"},      // NV_PFB_PRI_MMU_WPR2_ADDR_LO/HI: HI != 0 = a WPR2 (GSP-RM) region is up
  {0x1fa828, "WPR2_ADDR_HI"},
  {0x110040, "GSP_MAILBOX0"},      // GSP falcon at 0x110000 (NV_PGSP)
  {0x110044, "GSP_MAILBOX1"},
  {0x110080, "GSP_OS"},
  {0x1100f4, "GSP_HWCFG2"},        // bit 10 = RISC-V core present
  {0x110100, "GSP_CPUCTL"},        // halted 4:4, stopped 5:5
  {0x111240, "GSP_RISCV_STATUS"},  // NV_FALCON2_GSP_BASE + CORE_SWITCH_RISCV_STATUS, bit 0 = RISC-V active
  {0x840040, "SEC2_MAILBOX0"},     // SEC2 falcon at 0x840000 (NV_PSEC)
  {0x840044, "SEC2_MAILBOX1"},
  {0x840080, "SEC2_OS"},
  {0x8400f4, "SEC2_HWCFG2"},
  {0x840100, "SEC2_CPUCTL"},
};

const uint32_t kDevInfo = 0x022700, kDevInfoCount = 64;   // NV_PTOP_DEVICE_INFO(i), 64 dwords
const uint32_t kMmioNeeded = 0x1000000;                     // BAR0 is 16 MB on Turing

inline uint32_t rd(volatile uint8_t *mmio, uint32_t off) {
  return *reinterpret_cast<volatile uint32_t *>(mmio + off);
}

void put(OSDictionary *d, const char *key, uint64_t v, unsigned bits = 32) {
  if (!d) return;
  OSNumber *n = OSNumber::withNumber(v, bits);
  if (n) { d->setObject(key, n); n->release(); }
}

} // namespace

IOService *NVProbe::probe(IOService *provider, SInt32 *score) {
  uint32_t mode = 1;
  PE_parse_boot_argn("nvprobe", &mode, sizeof(mode));
  if (mode == 0) { LOG("disabled by nvprobe=0"); return nullptr; }
  IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider);
  if (!pci) return nullptr;
  // Read ids and class from config space: WhateverGreen's -wegnoegpu and DeviceProperties can rewrite the
  // registry properties, never the hardware.
  uint16_t ven = pci->configRead16(kIOPCIConfigVendorID), dev = pci->configRead16(kIOPCIConfigDeviceID);
  uint8_t cls = pci->configRead8(kIOPCIConfigClassCode + 2);
  if (ven != 0x10de || cls != 0x03) {
    LOG("ignoring %04x:%04x class 0x%02x (not the NVIDIA display function)", ven, dev, cls);
    return nullptr;
  }
  return IOService::probe(provider, score);
}

void NVProbe::readConfig(IOPCIDevice *pci, OSDictionary *out) {
  struct { uint8_t off; uint8_t size; const char *name; } cfg[] = {
    {0x00, 2, "vendor"}, {0x02, 2, "device"}, {0x04, 2, "command"}, {0x06, 2, "status"},
    {0x08, 4, "class_rev"}, {0x2c, 2, "subsys_vendor"}, {0x2e, 2, "subsys_id"},
    {0x10, 4, "bar0"},                         // 16 MB registers
    {0x14, 4, "bar1_lo"}, {0x18, 4, "bar1_hi"}, // VRAM aperture (256 MB)
    {0x1c, 4, "bar3_lo"}, {0x20, 4, "bar3_hi"}, // instance memory aperture
    {0x24, 4, "bar5_io"}, {0x30, 4, "rom_bar"},
  };
  for (auto &c : cfg) {
    uint32_t v = c.size == 1 ? pci->configRead8(c.off) : c.size == 2 ? pci->configRead16(c.off)
                                                                      : pci->configRead32(c.off);
    LOG("cfg %-14s 0x%02x = 0x%08x", c.name, c.off, v);
    put(out, c.name, v);
  }
}

void NVProbe::readMmio(volatile uint8_t *mmio, uint64_t len, OSDictionary *out) {
  uint32_t boot0 = rd(mmio, 0);
  LOG("mmio len 0x%llx PMC_BOOT_0 0x%08x", len, boot0);
  if (boot0 == 0xffffffff) {   // link down / device in D3cold: every further read is meaningless
    LOG("BAR0 reads all-ones: GPU powered off or link down, stopping");
    put(out, "PMC_BOOT_0", boot0);
    return;
  }
  uint32_t boot42 = rd(mmio, 0xa00);
  uint32_t id = boot42 ? boot42 : boot0;
  LOG("chip: architecture 0x%02x implementation 0x%x -> %s 0x%03x", (id >> 24) & 0x1f, (id >> 20) & 0xf,
      ((id >> 24) & 0x1f) == 0x16 ? "Turing TU1" : "chip", (id >> 20) & 0x1ff);
  put(out, "chip_id", (id >> 20) & 0x1ff);

  OSDictionary *raw = OSDictionary::withCapacity(32);
  for (auto &r : kRegs) {
    uint32_t v = rd(mmio, r.off);
    LOG("reg %-22s 0x%06x = 0x%08x", r.name, r.off, v);
    put(raw, r.name, v);
  }
  if (out && raw) out->setObject("mmio", raw);
  if (raw) raw->release();

  // NV_PTOP_DEVICE_INFO: the chip's own list of engines (graphics, copy engines, NVDEC/NVENC, SEC2, GSP...) with
  // their PRI base, reset bit, interrupt bit and runlist. Chained entries; logged raw, decoded on the Mac side.
  OSDictionary *top = OSDictionary::withCapacity(kDevInfoCount);
  char key[8];
  for (uint32_t i = 0; i < kDevInfoCount; i++) {
    uint32_t v = rd(mmio, kDevInfo + i * 4);
    if (!v) continue;
    snprintf(key, sizeof key, "%02u", i);
    LOG("devinfo %02u = 0x%08x", i, v);
    put(top, key, v);
  }
  if (out && top) out->setObject("PTOP_DEVICE_INFO", top);
  if (top) top->release();
}

bool NVProbe::start(IOService *provider) {
  if (!IOService::start(provider)) return false;
  IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider);
  if (!pci) return false;
  LOG("start (read-only)");

  OSDictionary *out = OSDictionary::withCapacity(32);
  readConfig(pci, out);

  uint16_t cmd = pci->configRead16(kIOPCIConfigCommand);
  if (!(cmd & kIOPCICommandMemorySpace)) {
    LOG("memory decoding off (command 0x%04x), skipping MMIO", cmd);
  } else if (IOMemoryMap *map = pci->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0)) {
    uint64_t len = map->getLength();
    volatile uint8_t *mmio = reinterpret_cast<volatile uint8_t *>(map->getVirtualAddress());
    if (!mmio || len < kMmioNeeded) LOG("BAR0 map too small (0x%llx)", len);
    else readMmio(mmio, len, out);
    map->release();
  } else {
    LOG("BAR0 map failed");
  }

  if (out) { setProperty("NVProbe", out); out->release(); }
  LOG("done");
  return true;
}

void NVProbe::stop(IOService *provider) {
  IOService::stop(provider);
}
