// NVFwsec: boot stage 1 for the P15's TU117 - run the VBIOS's FWSEC_PROD in its FRTS mode on the GSP falcon, which
// carves the 1 MB FRTS region and WPR2 at the top of VRAM (gsp-boot.md step 2). This is the first code that
// writes to the GPU; NVProbe calls it only with boot-arg nvboot=1 and only when every precondition holds.
//
// Steps (register meanings: open-gpu-kernel-modules 570.144 published/turing/tu102 headers; flow: gsp-boot.md):
//  1. FRTS offset = (VGA workspace base rounded down to 128 KB) - 1 MB, like nouveau's r535 layout.
//  2. Two physically contiguous sysmem buffers hold the FWSEC IMEM and DMEM images; the DMEM copy gets the FRTS command
//     patched into its DMEMMAPPER interface (init_cmd 0x15 + READ_VBIOS and FRTS_REGION descriptors).
//  3. Reset the GSP falcon, put the generic bootloader at the top of IMEM and its DMA descriptor at DMEM 0; the
//     bootloader DMAs the signed FWSEC image in (falcon DMA index 4 = physical coherent sysmem) and runs it in HS mode.
//  4. Wait for the falcon to halt, then check VBIOS scratch 0x0e (FRTS error code) and WPR2 LO/HI.

#include <IOKit/IOLib.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODMACommand.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include "nvfw_blobs.h"

#define LOG(fmt, ...) IOLog("NVProbe: fwsec: " fmt "\n", ##__VA_ARGS__)

namespace {

const uint32_t kGsp = 0x110000;             // GSP falcon
const uint32_t kGspFbif = 0x110600;         // its FBIF (DMA interface)
const uint32_t kGspEngine = 0x1103c0;       // NV_PGSP_FALCON_ENGINE, bit 0 = reset
// falcon register offsets (dev_falcon_v4)
const uint32_t kMailbox0 = 0x040, kMailbox1 = 0x044, kRm = 0x084, kCpuctl = 0x100, kBootvec = 0x104,
               kHwcfg = 0x108, kDmactl = 0x10c, kCpuctlAlias = 0x130, kImemc = 0x180, kImemd = 0x184,
               kImemt = 0x188, kDm