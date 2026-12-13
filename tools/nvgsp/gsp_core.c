// gsp_core.c: the shared core of the T2000 driver tools - NVBoot user client access, GSP-RM boot (gspBoot), attach
// (gspAttach), RPCs (rmAlloc/rmControl/rmFree), GPU contexts with our own page tables, channels, VRAM, the GR golden
// context, QMDs and compute dispatch. Not compiled on its own: tools/nvgsp/nvgsp.c (CLI) and tools/nvgpud/nvgpud.c
// (daemon) #include it, so everything stays static and each program uses what it needs.
// Reference: ref/open-gpu-kernel-modules @570.144 (src/kernel/gpu/gsp/...), notes in gsp-boot.md.

#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <math.h>
#include <sys/sysctl.h>
#include <sys/file.h>
#include <fcntl.h>
#include "msgq/msgq.h"
#include "msgq/msgq_priv.h"  // to rebuild the queue handle from shared memory when attaching
#include "nvos.h"
#include "class/cl0000.h"
#include "class/cl0080.h"
#include "class/cl2080.h"
#include "class/clb0b5sw.h"
#include "class/cl90f1.h"
#include "class/clc46f.h"
#include "class/clc5b5.h"
#include "class/clc597.h"
#include "class/clc5c0.h"
#include "alloc/alloc_channel.h"
#include "ctrl/ctrl90f1.h"
#include "ctrl/ctrla06f/ctrla06fgpfifo.h"
#include "ctrl/ctrlc36f.h"
#include "ctrl/ctrl2080/ctrl2080ce.h"
#include "ctrl/ctrl2080/ctrl2080internal.h"
#include "ctrl/ctrl0080/ctrl0080fifo.h"
#include "nv_static_info.h"
_Static_assert(sizeof(GspStaticConfigInfo) == 0x678, "GspStaticConfigInfo (570.144)");

#define FW "ref/linux-firmware/nvidia/"

// ---------------------------------------------------------------- kext user client
static io_connect_t gConn;

static uint32_t rd(uint32_t off) {
  uint64_t in = off, out = 0; uint32_t n = 1;
  if (IOConnectCallScalarMethod(gConn, 0, &in, 1, &out, &n) != KERN_SUCCESS) { fprintf(stderr, "rd 0x%x failed\n", off); exit(1); }
  return (uint32_t)out;
}
static void wr(uint32_t off, uint32_t v) {
  uint64_t in[2] = {off, v};
  if (IOConnectCallScalarMethod(gConn, 1, in, 2, NULL, NULL) != KERN_SUCCESS) { fprintf(stderr, "wr 0x%x failed\n", off); exit(1); }
}
static uint32_t cfg(uint32_t off) {
  uint64_t in = off, out = 0; uint32_t n = 1;
  IOConnectCallScalarMethod(gConn, 4, &in, 1, &out, &n);
  return (uint32_t)out;
}

typedef struct { uint64_t id, pages, size; uint8_t *va; uint64_t *pa; const char *name; } Buf;

// flags bit0 = physically contiguous, bit1 = below 4 GiB
static Buf alloc(const char *name, uint64_t size, uint64_t flags) {
  Buf b = {0}; b.name = name;
  uint64_t in[2] = {size, flags}, out[2]; uint32_t n = 2;
  kern_return_t kr = IOConnectCallScalarMethod(gConn, 2, in, 2, out, &n);
  if (kr != KERN_SUCCESS) { fprintf(stderr, "alloc %s (0x%llx) failed 0x%x\n", name, size, kr); exit(1); }
  b.id = out[0]; b.pages = out[1]; b.size = b.pages << 12;
  b.pa = calloc(b.pages, 8);
  for (uint64_t i = 0; i < b.pages; i++) {
    uint64_t pin[2] = {b.id, i}; uint32_t m = 1;
    if (IOConnectCallScalarMethod(gConn, 3, pin, 2, &b.pa[i], &m) != KERN_SUCCESS) { fprintf(stderr, "page %s/%llu failed\n", name, i); exit(1); }
  }
  mach_vm_address_t addr = 0; mach_vm_size_t sz = 0;
  kr = IOConnectMapMemory64(gConn, (uint32_t)b.id, mach_task_self(), &addr, &sz, kIOMapAnywhere);
  if (kr != KERN_SUCCESS || sz < b.size) { fprintf(stderr, "map %s failed 0x%x\n", name, kr); exit(1); }
  b.va = (uint8_t *)addr;
  if (flags & 1)
    for (uint64_t i = 1; i < b.pages; i++)
      if (b.pa[i] != b.pa[0] + (i << 12)) { fprintf(stderr, "%s not contiguous\n", name); exit(1); }
  printf("  buf %-8s id %2llu %6llu pages pa0 0x%llx\n", name, b.id, b.pages, b.pa[0]);
  return b;
}

static void freeBuf(Buf *b) {
  IOConnectUnmapMemory64(gConn, (uint32_t)b->id, mach_task_self(), (mach_vm_address_t)b->va);
  uint64_t in = b->id;
  if (IOConnectCallScalarMethod(gConn, 5, &in, 1, NULL, NULL) != KERN_SUCCESS) printf("  free buffer %llu failed\n", b->id);
  free(b->pa);
  memset(b, 0, sizeof(*b));
}

// ---------------------------------------------------------------- files
static uint8_t *readFile(const char *path, size_t *len) {
  FILE *f = fopen(path, "rb");
  if (!f) { fprintf(stderr, "cannot open %s (run from the repo root)\n", path); exit(1); }
  fseek(f, 0, SEEK_END); *len = ftell(f); fseek(f, 0, SEEK_SET);
  uint8_t *p = malloc(*len);
  if (fread(p, 1, *len, f) != *len) { fprintf(stderr, "short read %s\n", path); exit(1); }
  fclose(f);
  return p;
}
static uint32_t u32(const uint8_t *p, size_t off) { uint32_t v; memcpy(&v, p + off, 4); return v; }

// Section lookup in the GSP ELF64 container (_kgspFwContainerGetSection).
static const uint8_t *elfSection(const uint8_t *e, size_t len, const char *want, uint64_t *size) {
  uint64_t shoff; memcpy(&shoff, e + 0x28, 8);
  uint16_t shentsize, shnum, shstrndx;
  memcpy(&shentsize, e + 0x3a, 2); memcpy(&shnum, e + 0x3c, 2); memcpy(&shstrndx, e + 0x3e, 2);
  uint64_t strOff; memcpy(&strOff, e + shoff + shstrndx * shentsize + 0x18, 8);
  for (int i = 0; i < shnum; i++) {
    const uint8_t *sh = e + shoff + i * shentsize;
    const char *nm = (const char *)e + strOff + u32(sh, 0);
    uint64_t off, sz; memcpy(&off, sh + 0x18, 8); memcpy(&sz, sh + 0x20, 8);
    if (!strcmp(nm, want) && off + sz <= len) { *size = sz; return e + off; }
  }
  fprintf(stderr, "ELF section %s not found\n", want); exit(1);
}

// ---------------------------------------------------------------- RM structures (hand-ported, natural alignment
// as on both x86_64 CPU-RM and RV64 GSP-RM)
typedef struct {
  uint64_t magic, revision, sysmemAddrOfRadix3Elf, sizeOfRadix3Elf, sysmemAddrOfBootloader, sizeOfBootloader;
  uint64_t bootloaderCodeOffset, bootloaderDataOffset, bootloaderManifestOffset, sysmemAddrOfSignature, sizeOfSignature;
  uint64_t gspFwRsvdStart, nonWprHeapOffset, nonWprHeapSize, gspFwWprStart, gspFwHeapOffset, gspFwHeapSize;
  uint64_t gspFwOffset, bootBinOffset, frtsOffset, frtsSize, gspFwWprEnd, fbSize, vgaWorkspaceOffset, vgaWorkspaceSize;
  uint64_t bootCount;
  uint32_t partitionRpcPadding[4]; uint64_t sysmemAddrOfCrashReportQueue; uint32_t sizeOfCrashReportQueue, pad1;
  uint8_t gspFwHeapVfPartitionCount, flags, padding[2]; uint32_t pmuReservedSize;
  uint64_t verified;
} GspFwWprMeta;
_Static_assert(sizeof(GspFwWprMeta) == 256, "GspFwWprMeta");

typedef struct { uint64_t id8, pa, size; uint8_t kind, loc; } LibosMemoryRegionInitArgument;
_Static_assert(sizeof(LibosMemoryRegionInitArgument) == 32, "libos arg");

typedef struct {
  struct { uint64_t sharedMemPhysAddr; uint32_t pageTableEntryCount; uint64_t cmdQueueOffset, statQueueOffset; } mq;
  struct { uint32_t oldLevel, flags; uint8_t bInPMTransition; } sr;
  uint32_t gpuInstance;
  uint8_t bDmemStack;
  struct { uint64_t pa, size; } profilerArgs;
} GSP_ARGUMENTS_CACHED;

typedef struct { uint16_t deviceID, vendorID, subdeviceID, subvendorID; uint8_t revisionID; } BUSINFO;
typedef struct { uint32_t acpiId, mode, status; } MUX_ELEM;
typedef struct {
  uint8_t bValid;
  struct { uint32_t status, acpiIdListLen, acpiIdList[16]; } dod;
  struct { uint32_t status, jtCaps; uint16_t jtRevId; uint8_t bSBIOSCaps; } jt;
  struct { uint32_t tableLen; MUX_ELEM modeT[16], partT[16], stateT[16]; } mux;
  struct { uint32_t status, optimusCaps; } caps;
} ACPI_METHOD_DATA;
typedef struct {
  uint32_t totalVFs, firstVFOffset; uint64_t FirstVFBar0Address, FirstVFBar1Address, FirstVFBar2Address;
  uint8_t b64bitBar0, b64bitBar1, b64bitBar2;
} GSP_VF_INFO;
typedef struct {
  uint64_t gpuPhysAddr, gpuPhysFbAddr, gpuPhysInstAddr, gpuPhysIoAddr, nvDomainBusDeviceFunc, simAccessBufPhysAddr;
  uint64_t notifyOpSharedSurfacePhysAddr, pcieAtomicsOpMask, consoleMemSize, maxUserVa;
  uint32_t pciConfigMirrorBase, pciConfigMirrorSize, PCIDeviceID, PCISubDeviceID, PCIRevisionID, pcieAtomicsCplDeviceCapMask;
  uint8_t oorArch;
  uint64_t clPdbProperties;
  uint32_t Chipset;
  uint8_t bGpuBehindBridge, bFlrSupported, b64bBar0Supported, bMnocAvailable;
  uint32_t chipsetL1ssEnable;
  uint8_t bUpstreamL0sUnsupported, bUpstreamL1Unsupported, bUpstreamL1PorSupported, bUpstreamL1PorMobileOnly;
  uint8_t bSystemHasMux, upstreamAddressValid;
  BUSINFO FHBBusInfo, chipsetIDInfo;
  ACPI_METHOD_DATA acpiMethodData;
  uint32_t hypervisorType;
  uint8_t bIsPassthru;
  uint64_t sysTimerOffsetNs;
  GSP_VF_INFO gspVFInfo;
  uint8_t bIsPrimary, isGridBuild;
  struct { uint32_t linkCap; } pcieConfigReg;
  uint32_t gridBuildCsp;
  uint8_t bPreserveVideoMemoryAllocations, bTdrEventSupported, bFeatureStretchVblankCapable;
  uint8_t bEnableDynamicGranularityPageArrays, bClockBoostSupported, bRouteDispIntrsToCPU;
  uint64_t hostPageSize;
} GspSystemInfo;

typedef struct {
  uint32_t header_version, signature, length, function, rpc_result, rpc_result_private, sequence, cpuRmGfid;
} RpcHdr;
typedef struct {
  uint8_t authTagBuffer[16], aadBuffer[16];
  uint32_t checkSum, seqNum, elemCount, pad;
  RpcHdr rpc;
} QElemHdr;
_Static_assert(sizeof(QElemHdr) == 80, "queue element header");
#define QHDR 48u  // GSP_MSG_QUEUE_ELEMENT_HDR_SIZE = offsetof(rpc)

enum { FN_GSP_SET_SYSTEM_INFO = 72, FN_SET_REGISTRY = 73,
       EV_GSP_INIT_DONE = 0x1001, EV_RUN_CPU_SEQUENCER = 0x1002, EV_OS_ERROR_LOG = 0x1006, EV_UCODE_LIBOS_PRINT = 0x100c,
       EV_GSP_POST_NOCAT_RECORD = 0x1020 };

// ---------------------------------------------------------------- registers
enum {
  PMC_BOOT_0 = 0x0, LOCAL_MEMORY_RANGE = 0x100ce0, WPR2_LO = 0x1fa824, WPR2_HI = 0x1fa828, VGA_WORKSPACE = 0x625f04,
  GFW_BOOT = 0x118234, BSI_SECURE_SCRATCH_14 = 0x1180f8,
  GSP = 0x110000, GSP_FBIF = 0x110600, GSP_ENGINE = 0x1103c0, GSP_RISCV = 0x111000, GSP_QUEUE_HEAD0 = 0x110c00,
  SEC2 = 0x840000, SEC2_FBIF = 0x840600, SEC2_ENGINE = 0x8403c0,
  F_MAILBOX0 = 0x040, F_MAILBOX1 = 0x044, F_OS = 0x080, F_RM = 0x084, F_CPUCTL = 0x100, F_BOOTVEC = 0x104,
  F_DMACTL = 0x10c, F_CPUCTL_ALIAS = 0x130, F_HWCFG2 = 0x0f4,
  F_IMEMC = 0x180, F_IMEMD = 0x184, F_IMEMT = 0x188, F_DMEMC = 0x1c0, F_DMEMD = 0x1c4,
  FBIF_CTL = 0x024, RISCV_CORE_SWITCH_STATUS = 0x240,
};

static uint32_t gBoot0;

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }

// kflcnReset_TU102 = engine reset pulse (k*ResetHw_TU102) + wait for IMEM/DMEM scrubbing + FALCON_RM = chipId0.
static int falconReset(uint32_t base, uint32_t engine) {
  wr(engine, 1); for (int i = 0; i < 10; i++) (void)rd(engine);
  wr(engine, 0); for (int i = 0; i < 10; i++) (void)rd(engine);
  double t0 = now();
  while ((rd(base + F_DMACTL) & 0x6) != 0) if (now() - t0 > 1.0) { printf("  falcon 0x%x: scrub timeout\n", base); return -1; }
  wr(base + F_RM, gBoot0);
  return 0;
}
static void falconStart(uint32_t base) {
  if ((rd(base + F_CPUCTL) >> 6) & 1) wr(base + F_CPUCTL_ALIAS, 1u << 1); else wr(base + F_CPUCTL, 1u << 1);
}
static int falconWaitHalt(uint32_t base, double secs) {
  double t0 = now();
  while (!((rd(base + F_CPUCTL) >> 4) & 1)) if (now() - t0 > secs) return -1;
  return 0;
}
static void disableCtxReq(uint32_t base, uint32_t fbif) {
  wr(fbif + FBIF_CTL, rd(fbif + FBIF_CTL) | (1u << 7));  // ALLOW_PHYS_NO_CTX
  wr(base + F_DMACTL, 0);
}
static void imemCopy(uint32_t base, uint32_t dst, const uint8_t *src, uint32_t size, int secure, uint32_t tag) {
  wr(base + F_IMEMC, (dst & 0xff00) | (1u << 24) | ((secure ? 1u : 0u) << 28));
  tag >>= 8;
  for (uint32_t i = 0; i < size / 4; i++) {
    if ((i & 0x3f) == 0) wr(base + F_IMEMT, tag++ & 0xffff);
    wr(base + F_IMEMD, u32(src, i * 4));
  }
}
static void dmemCopy(uint32_t base, uint32_t dst, const uint8_t *src, uint32_t size) {
  wr(base + F_DMEMC, (dst & 0xfffc) | (1u << 24));
  for (uint32_t i = 0; i < size / 4; i++) wr(base + F_DMEMD, u32(src, i * 4));
}
static int riscvActive(void) { return rd(GSP_RISCV + RISCV_CORE_SWITCH_STATUS) & 1; }

static void dumpState(const char *why) {
  printf("--- state (%s)\n", why);
  printf("  GSP  mbox0 0x%08x mbox1 0x%08x cpuctl 0x%08x os 0x%08x riscv-active %d\n", rd(GSP + F_MAILBOX0),
         rd(GSP + F_MAILBOX1), rd(GSP + F_CPUCTL), rd(GSP + F_OS), riscvActive());
  printf("  SEC2 mbox0 0x%08x mbox1 0x%08x cpuctl 0x%08x\n", rd(SEC2 + F_MAILBOX0), rd(SEC2 + F_MAILBOX1), rd(SEC2 + F_CPUCTL));
  printf("  WPR2 lo 0x%x hi 0x%x  BSI_SCRATCH_14 0x%08x\n", (rd(WPR2_LO) >> 4) & 0xfffffff, (rd(WPR2_HI) >> 4) & 0xfffffff,
         rd(BSI_SECURE_SCRATCH_14));
}

// ---------------------------------------------------------------- message queues (message_queue_cpu.c)
static msgqHandle gQ;
static uint32_t gTxSeq, gRxSeq;
static uint8_t gElem[16 * 4096] __attribute__((aligned(4096)));

static uint32_t checkSum32(const void *p, uint32_t len) {
  const uint64_t *q = p; uint64_t c = 0;
  for (uint32_t i = 0; i < (len + 7) / 8; i++) c ^= q[i];
  return (uint32_t)(c >> 32) ^ (uint32_t)c;
}

static int sendRpc(uint32_t function, const void *payload, uint32_t payloadLen) {
  memset(gElem, 0, sizeof(gElem));
  QElemHdr *e = (QElemHdr *)gElem;
  e->rpc.header_version = 0x03000000; e->rpc.signature = 0x43505256;
  e->rpc.rpc_result = e->rpc.rpc_result_private = 0xffffffff;
  e->rpc.function = function; e->rpc.length = sizeof(RpcHdr) + payloadLen;
  memcpy(gElem + sizeof(QElemHdr), payload, payloadLen);
  uint32_t msgLen = QHDR + e->rpc.length;
  if (msgLen > sizeof(gElem)) return -1;
  e->seqNum = gTxSeq; e->elemCount = (msgLen + 4095) / 4096; e->checkSum = 0;
  e->checkSum = checkSum32(gElem, msgLen);
  for (uint32_t i = 0; i < e->elemCount; i++) {
    void *dst = msgqTxGetWriteBuffer(gQ, i);
    if (!dst) { printf("  cmd queue full\n"); return -1; }
    memcpy(dst, gElem + i * 4096, 4096);
  }
  __sync_synchronize();
  if (msgqTxSubmitBuffers(gQ, e->elemCount) != 0) return -1;
  __sync_synchronize();
  wr(GSP_QUEUE_HEAD0, 0);  // kgspSetCmdQueueHead_TU102: doorbell
  gTxSeq++;
  return 0;
}

// Returns 1 with a message in gElem, 0 if none, -1 on a bad message.
static int recvRpc(void) {
  __sync_synchronize();
  const uint8_t *first = msgqRxGetReadBuffer(gQ, 0);
  if (!first) return 0;
  memcpy(gElem, first, 4096);
  QElemHdr *e = (QElemHdr *)gElem;
  uint32_t n = e->elemCount;
  if (n == 0 || n > 16) { printf("  bad elemCount %u\n", n); msgqRxMarkConsumed(gQ, 1); return -1; }
  for (uint32_t i = 1; i < n; i++) {
    const uint8_t *p = msgqRxGetReadBuffer(gQ, i);
    if (!p) return 0;  // partial; try again later
    memcpy(gElem + i * 4096, p, 4096);
  }
  uint32_t len = QHDR + e->rpc.length;
  int ok = len <= n * 4096 && checkSum32(gElem, len) == 0;
  if (e->seqNum != gRxSeq) printf("  rx seq %u, expected %u\n", e->seqNum, gRxSeq);
  gRxSeq = e->seqNum + 1;
  msgqRxMarkConsumed(gQ, n);
  if (!ok) { printf("  rx checksum/length bad (fn 0x%x len %u)\n", e->rpc.function, e->rpc.length); return -1; }
  return 1;
}

// ---------------------------------------------------------------- sequencer (kgspExecuteSequencerBuffer)
static Buf gLibosArgs;
static int runSequencer(const uint32_t *p, uint32_t len) {
  uint32_t bufDw = p[0], end = p[1];
  const uint32_t *cmd = p + 10;  // bufferSizeDWord, cmdIndex, regSaveArea[8], commandBuffer[]
  if (end > bufDw || 40 + end * 4 > len) { printf("  sequencer: bad sizes %u/%u\n", end, bufDw); return -1; }
  static const uint32_t payload[] = {2, 3, 5, 1, 2, 0, 0, 0, 0};
  for (uint32_t i = 0; i < end;) {
    uint32_t op = cmd[i++];
    if (op > 8 || i + payload[op] > end) { printf("  sequencer: bad op %u at %u\n", op, i - 1); return -1; }
    const uint32_t *a = cmd + i;
    switch (op) {
    case 0: printf("    seq WRITE  0x%06x = 0x%08x\n", a[0], a[1]); wr(a[0], a[1]); break;
    case 1: { uint32_t v = (rd(a[0]) & ~a[1]) | a[2]; printf("    seq MODIFY 0x%06x &~0x%x |0x%x -> 0x%08x\n", a[0], a[1], a[2], v); wr(a[0], v); break; }
    case 2: {
      printf("    seq POLL   0x%06x & 0x%x == 0x%x (timeout %u us)\n", a[0], a[1], a[2], a[3]);
      double t0 = now(), lim = (a[3] ? a[3] : 4000000) * 1e-6;
      while ((rd(a[0]) & a[1]) != a[2])
        if (now() - t0 > lim) { printf("    poll timeout, val 0x%08x err 0x%x\n", rd(a[0]), a[4]); return -1; }
      break;
    }
    case 3: printf("    seq DELAY  %u us\n", a[0]); usleep(a[0]); break;
    case 4: printf("    seq STORE  0x%06x -> save[%u] (ignored)\n", a[0], a[1]); break;
    case 5: printf("    seq CORE_RESET\n"); falconReset(GSP, GSP_ENGINE); disableCtxReq(GSP, GSP_FBIF); break;
    case 6: printf("    seq CORE_START\n"); falconStart(GSP); break;
    case 7: printf("    seq CORE_WAIT_FOR_HALT\n"); if (falconWaitHalt(GSP, 4.0)) { printf("    halt timeout\n"); return -1; } break;
    case 8: {  // kgspExecuteSequencerCommand_TU102 CORE_RESUME
      printf("    seq CORE_RESUME\n");
      falconReset(GSP, GSP_ENGINE);
      wr(GSP + F_MAILBOX0, (uint32_t)gLibosArgs.pa[0]); wr(GSP + F_MAILBOX1, (uint32_t)(gLibosArgs.pa[0] >> 32));
      falconStart(SEC2);
      double t0 = now();
      while (!((rd(BSI_SECURE_SCRATCH_14) >> 26) & 1)) if (now() - t0 > 4.0) { printf("    resume timeout\n"); return -1; }
      if (rd(SEC2 + F_MAILBOX0) != 0 || !riscvActive()) { printf("    resume failed, sec2 mbox0 0x%x\n", rd(SEC2 + F_MAILBOX0)); return -1; }
      break;
    }
    }
    i += payload[op];
  }
  return 0;
}

// ---------------------------------------------------------------- main
static uint64_t alignDown(uint64_t v, uint64_t a) { return v & ~(a - 1); }
static uint64_t alignUp(uint64_t v, uint64_t a) { return (v + a - 1) & ~(a - 1); }
static uint64_t id8(const char *s) { uint64_t v = 0; for (int i = 0; i < 8 && s[i]; i++) v = (v << 8) | (uint8_t)s[i]; return v; }

// ---------------------------------------------------------------- event + reply handling
static const char *kStateFile = "build/nvgsp/state.txt";

// Handle one received message that is not the reply we wait for. Returns -1 on a fatal problem.
// Robust-channel (RC) events seen so far: GSP-RM stopped a channel (chid) with an Xid. Callers compare gRcCount.
static uint32_t gRcCount, gRcChid, gRcXid;
static int handleEvent(void) {
  QElemHdr *e = (QElemHdr *)gElem;
  const uint8_t *pl = gElem + sizeof(QElemHdr);
  uint32_t plLen = e->rpc.length - sizeof(RpcHdr);
  printf("  <- fn 0x%04x len %u result 0x%x seq %u\n", e->rpc.function, e->rpc.length, e->rpc.rpc_result, e->seqNum);
  if (e->rpc.function == EV_RUN_CPU_SEQUENCER) {
    if (runSequencer((const uint32_t *)pl, plLen)) { dumpState("sequencer failed"); return -1; }
  } else if (e->rpc.function == EV_OS_ERROR_LOG || e->rpc.function == EV_UCODE_LIBOS_PRINT) {
    printf("     %.*s\n", (int)plLen, (const char *)pl + (e->rpc.function == EV_OS_ERROR_LOG ? 4 : 0));
  } else if (e->rpc.function == 0x1004 && plLen >= 48) {  // RC_TRIGGERED (rpc_rc_triggered_v17_02)
    uint32_t w[12]; memcpy(w, pl, sizeof(w));
    gRcCount++; gRcChid = w[1]; gRcXid = w[4];
    printf("     RC: engine 0x%x chid %u exceptLevel %u exceptType %u (Xid) scope %u mmuFault 0x%08x%08x type %u\n", w[0], w[1],
           w[3], w[4], w[5], w[8], w[7], w[9]);
  } else if (e->rpc.function == 0x1005) {
    printf("     MMU_FAULT_QUEUED (fault details go to the client shadow fault buffer; none set up)\n");
  } else if (e->rpc.function == EV_GSP_POST_NOCAT_RECORD && plLen >= 0x64) {
    uint32_t pc; memcpy(&pc, pl + 0x60, 4);
    printf("     NOCAT type %u '%s' pc 0x%08x\n", u32(pl, 0x10), (const char *)pl + 0x18, pc);
    if (u32(pl, 0x10) == 3 || u32(pl, 0x10) == 4) {  // FECS / GR records: print the non-text words
      printf("       ");
      for (uint32_t o = 0x58; o + 4 <= plLen && o < 0x200; o += 4) { uint32_t w = u32(pl, o); if (w) printf(" %03x:%08x", o, w); }
      printf("\n");
    }
  }
  return 0;
}

// Wait for the reply to `function` (_kgspRpcRecvPoll), serving events meanwhile. Reply is left in gElem.
static int waitRpc(uint32_t function, double secs) {
  double t0 = now();
  for (;;) {
    int r = recvRpc();
    if (r == 0) {
      if (now() - t0 > secs) { printf("  timeout waiting for fn 0x%x\n", function); dumpState("rpc timeout"); return -1; }
      if (!riscvActive()) { dumpState("RISC-V stopped"); return -1; }
      usleep(200);
      continue;
    }
    if (r < 0) continue;
    if (((QElemHdr *)gElem)->rpc.function == function) return 0;
    if (handleEvent()) return -1;
  }
}

static RpcHdr *replyHdr(void) { return &((QElemHdr *)gElem)->rpc; }
static uint8_t *replyData(void) { return gElem + sizeof(QElemHdr); }

// Rebuild the CPU side of the queues from shared memory without touching the headers GSP-RM reads.
// With MSGQ_FLAGS_SWAP_RX on both sides, our status-queue read pointer lives in the command queue's rx header and
// GSP-RM's command-queue read pointer in the status queue's rx header (msgqRxLink/msgqTxCreate).
static int attachQueues(uint8_t *base, uint32_t ptSize, uint32_t cmdQ, uint32_t statQ) {
  uint8_t *cmd = base + ptSize, *st = cmd + cmdQ;
  msgqTxHeader *ctx = (msgqTxHeader *)cmd, *stx = (msgqTxHeader *)st;
  if (ctx->size != cmdQ || stx->size != statQ || ctx->msgSize != 4096 || stx->msgSize != 4096 ||
      !(ctx->flags & MSGQ_FLAGS_SWAP_RX) || !(stx->flags & MSGQ_FLAGS_SWAP_RX)) {
    printf("queue headers do not look like a live GSP queue pair\n"); return -1;
  }
  msgqMetadata *m = calloc(1, sizeof(msgqMetadata));
  m->pOurTxHdr = ctx; m->pOurRxHdr = (msgqRxHeader *)(cmd + ctx->rxHdrOff); m->pOurEntries = cmd + ctx->entryOff;
  m->pTheirTxHdr = stx; m->pTheirRxHdr = (msgqRxHeader *)(st + stx->rxHdrOff); m->pTheirEntries = st + stx->entryOff;
  m->tx = *ctx; m->rx = *stx;
  m->txLinked = m->rxLinked = m->rxSwapped = NV_TRUE;
  m->pWriteOutgoing = &m->pOurTxHdr->writePtr;
  m->pReadOutgoing = &m->pOurRxHdr->readPtr;
  m->pReadIncoming = &m->pTheirRxHdr->readPtr;
  m->pWriteIncoming = &m->pTheirTxHdr->writePtr;
  m->rxReadPtr = m->pOurRxHdr->readPtr;
  gQ = m;
  // Sequence numbers continue from the last message in each ring (all our messages so far are single-element).
  uint32_t lastTx = (ctx->writePtr + ctx->msgCount - 1) % ctx->msgCount;
  uint32_t lastRx = (m->rxReadPtr + stx->msgCount - 1) % stx->msgCount;
  gTxSeq = ((QElemHdr *)(m->pOurEntries + lastTx * 4096))->seqNum + 1;
  gRxSeq = ((QElemHdr *)(m->pTheirEntries + lastRx * 4096))->seqNum + 1;
  printf("attached: cmd write %u (GSP read %u), status write %u (our read %u), next tx seq %u, rx seq %u\n",
         ctx->writePtr, m->pTheirRxHdr->readPtr, stx->writePtr, m->rxReadPtr, gTxSeq, gRxSeq);
  return 0;
}

static uint64_t bootTime(void) {
  struct timeval tv; size_t len = sizeof(tv);
  sysctlbyname("kern.boottime", &tv, &len, NULL, 0);
  return (uint64_t)tv.tv_sec;
}

static Buf mapBuf(uint32_t id, const char *name) {
  Buf b = {0}; b.id = id; b.name = name;
  mach_vm_address_t addr = 0; mach_vm_size_t sz = 0;
  if (IOConnectMapMemory64(gConn, id, mach_task_self(), &addr, &sz, kIOMapAnywhere) != KERN_SUCCESS) {
    fprintf(stderr, "map buffer %u failed\n", id); exit(1);
  }
  b.va = (uint8_t *)addr; b.size = sz; b.pages = sz >> 12;
  return b;
}

// ---- post-boot RPCs (kgspInitRm after the boot loop)
enum { FN_FREE = 10, FN_SET_GUEST_SYSTEM_INFO = 1, FN_GET_GSP_STATIC_INFO = 65, FN_GSP_RM_CONTROL = 76, FN_GSP_RM_ALLOC = 103 };

typedef struct {
  uint32_t vgxVersionMajorNum, vgxVersionMinorNum, guestDriverVersionBufferLength, guestVersionBufferLength;
  uint32_t guestTitleBufferLength, guestClNum;
  char guestDriverVersion[0x100], guestVersion[0x100], guestTitle[0x100];
} RpcSetGuestSystemInfo;  // rpc_set_guest_system_info_v03_00

static GspStaticConfigInfo gSci;  // GET_GSP_STATIC_INFO reply from gspInit
static int gspInit(void) {
  RpcSetGuestSystemInfo g; memset(&g, 0, sizeof(g));
  g.vgxVersionMajorNum = 0x29; g.vgxVersionMinorNum = 0x0c;  // VGX_MAJOR/MINOR_VERSION_NUMBER (vgpu_version.h)
  g.guestDriverVersionBufferLength = g.guestVersionBufferLength = g.guestTitleBufferLength = 0x100;
  strcpy(g.guestDriverVersion, "570.144");
  strcpy(g.guestVersion, "rel/gpu_drv/r570/r570_00-407");
  strcpy(g.guestTitle, "IrisXeMetal nvgsp (macOS)");
  g.guestClNum = 35817632;
  printf("-> SET_GUEST_SYSTEM_INFO\n");
  if (sendRpc(FN_SET_GUEST_SYSTEM_INFO, &g, sizeof(g)) || waitRpc(FN_SET_GUEST_SYSTEM_INFO, 5.0)) return -1;
  RpcSetGuestSystemInfo *r = (RpcSetGuestSystemInfo *)replyData();
  printf("   result 0x%x private 0x%x, vgx version %u.%u\n", replyHdr()->rpc_result, replyHdr()->rpc_result_private,
         r->vgxVersionMajorNum, r->vgxVersionMinorNum);

  memset(&gSci, 0, sizeof(gSci));
  printf("-> GET_GSP_STATIC_INFO (0x%zx bytes)\n", sizeof(gSci));
  if (sendRpc(FN_GET_GSP_STATIC_INFO, &gSci, sizeof(gSci)) || waitRpc(FN_GET_GSP_STATIC_INFO, 5.0)) return -1;
  printf("   result 0x%x, reply length %u\n", replyHdr()->rpc_result, replyHdr()->length);
  if (replyHdr()->rpc_result) return -1;
  memcpy(&gSci, replyData(), sizeof(gSci));
  FILE *f = fopen("p15/gsp/static-info.bin", "wb");
  if (f) { fwrite(&gSci, 1, sizeof(gSci), f); fclose(f); }
  printf("   GPU name        '%s' (short '%s')\n", (char *)gSci.gpuNameString, (char *)gSci.gpuShortNameString);
  printf("   fb_length       0x%llx (%llu MiB), bus width %u, ram type %u, L2 %u KiB\n", gSci.fb_length,
         gSci.fb_length >> 20, gSci.fb_bus_width, gSci.fb_ram_type, gSci.l2_cache_size >> 10);
  printf("   fbio 0x%llx fbp 0x%llx  mobile %d quadro %d mig %d  vbios valid %d sub %04x:%04x\n", gSci.fbio_mask,
         gSci.fbp_mask, gSci.bIsMobile, gSci.bIsQuadroGeneric, gSci.bIsMigSupported, gSci.bVbiosValid, gSci.vbiosSubVendor,
         gSci.vbiosSubDevice);
  printf("   bar1Pde 0x%llx bar2Pde 0x%llx  internal client 0x%08x device 0x%08x subdevice 0x%08x\n", gSci.bar1PdeBase,
         gSci.bar2PdeBase, gSci.hInternalClient, gSci.hInternalDevice, gSci.hInternalSubdevice);
  printf("   fb regions %u:\n", gSci.fbRegionInfoParams.numFBRegions);
  for (NvU32 i = 0; i < gSci.fbRegionInfoParams.numFBRegions && i < 16; i++) {
    NV2080_CTRL_CMD_FB_GET_FB_REGION_FB_REGION_INFO *rg = &gSci.fbRegionInfoParams.fbRegion[i];
    printf("     [%u] 0x%010llx-0x%010llx reserved 0x%llx perf %u compr %d isoOnly %d protected %d\n", i, rg->base,
           rg->limit, rg->reserved, rg->performance, rg->supportCompressed, rg->supportISO, rg->bProtected);
  }
  printf("   fwWprLayoutOffset nonWprHeap 0x%llx frts 0x%llx\n", gSci.fwWprLayoutOffset.nonWprHeapOffset,
         gSci.fwWprLayoutOffset.frtsOffset);
  return 0;
}

typedef struct { uint32_t hClient, hParent, hObject, hClass, status, paramsSize, flags; uint8_t reserved[4]; } RpcRmAlloc;
typedef struct { uint32_t hClient, hObject, cmd, status, paramsSize, flags; } RpcRmControl;

static int rmAlloc(uint32_t hClient, uint32_t hParent, uint32_t hObject, uint32_t hClass, const void *params, uint32_t len) {
  uint8_t buf[sizeof(RpcRmAlloc) + 512];
  RpcRmAlloc *a = (RpcRmAlloc *)buf; memset(buf, 0, sizeof(buf));
  a->hClient = hClient; a->hParent = hParent; a->hObject = hObject; a->hClass = hClass; a->paramsSize = len;
  memcpy(buf + sizeof(*a), params, len);
  if (sendRpc(FN_GSP_RM_ALLOC, buf, sizeof(*a) + len) || waitRpc(FN_GSP_RM_ALLOC, 5.0)) return -1;
  RpcRmAlloc *r = (RpcRmAlloc *)replyData();
  printf("   RM_ALLOC class 0x%04x handle 0x%08x: rpc_result 0x%x status 0x%x\n", hClass, hObject, replyHdr()->rpc_result, r->status);
  return (replyHdr()->rpc_result || r->status) ? -1 : 0;
}

static int rmControl(uint32_t hClient, uint32_t hObject, uint32_t cmd, void *params, uint32_t len) {
  uint8_t buf[sizeof(RpcRmControl) + 2048];
  RpcRmControl *c = (RpcRmControl *)buf; memset(buf, 0, sizeof(buf));
  c->hClient = hClient; c->hObject = hObject; c->cmd = cmd; c->paramsSize = len;
  memcpy(buf + sizeof(*c), params, len);
  if (sendRpc(FN_GSP_RM_CONTROL, buf, sizeof(*c) + len) || waitRpc(FN_GSP_RM_CONTROL, 5.0)) return -1;
  RpcRmControl *r = (RpcRmControl *)replyData();
  printf("   RM_CONTROL 0x%08x on 0x%08x: rpc_result 0x%x status 0x%x\n", cmd, hObject, replyHdr()->rpc_result, r->status);
  memcpy(params, replyData() + sizeof(*r), len);
  return (replyHdr()->rpc_result || r->status) ? -1 : 0;
}

static int rmFree(uint32_t hRoot, uint32_t hParent, uint32_t hObject) {
  uint32_t p[4] = {hRoot, hParent, hObject, 0};  // NVOS00_PARAMETERS_v03_00
  // 30 s: freeing a client whose compute channel GSP-RM has to force-remove (Xid 45) took > 5 s (attach-asm1.txt).
  double t0 = now();
  if (sendRpc(FN_FREE, p, sizeof(p)) || waitRpc(FN_FREE, 30.0)) return -1;
  printf("   FREE 0x%08x: rpc_result 0x%x after %.2f s\n", hObject, replyHdr()->rpc_result, now() - t0);
  return replyHdr()->rpc_result ? -1 : 0;
}

// ---------------------------------------------------------------- M4: GPU context, memory, channels
// GSP-client flow (kernel_channel.c / gpu_vaspace.c / nouveau r535): the CPU side owns the page tables of a
// FERMI_VASPACE_A and hands GSP-RM the top three levels (COPY_SERVER_RESERVED_PDES) so GSP-RM can hang its 512 MB
// server range (4 GiB..4.5 GiB) off them and point channel instance blocks at our root. The CPU side also supplies
// instance block / RAMFC / USERD (VRAM, as CPU-RM does for GSP clients) and the CE fault method buffer, and picks
// the channel ID (encoded as USERD index/page in the flags).
enum { BAR0_WINDOW = 0x1700, PRAMIN = 0x700000, USERMODE_NOTIFY_CHANNEL_PENDING = 0x810090 };
static uint32_t gWin = 0xffffffff;
static void vramWindow(uint64_t addr) {
  uint32_t base = (uint32_t)(addr >> 16);
  if (base != gWin) { wr(BAR0_WINDOW, base); (void)rd(BAR0_WINDOW); gWin = base; }  // TARGET 0 = VID_MEM
}
static void vramWr(uint64_t addr, uint32_t v) { vramWindow(addr); wr(PRAMIN + (uint32_t)(addr & 0xffff), v); }
static uint32_t vramRd(uint64_t addr) { vramWindow(addr); return rd(PRAMIN + (uint32_t)(addr & 0xffff)); }

// GMMU ver2 entries (dev_mmu.ref.txt): PDE bit0 0 = PDE, 2:1 aperture (2 = sys coherent), 3 VOL, 53:8 addr>>12;
// PTE bit0 VALID, 2:1 aperture (0 = video, 2 = sys coherent), 3 VOL, addr>>12 at bit 8.
static uint64_t pdeSys(uint64_t pa) { return ((pa >> 12) << 8) | (2u << 1) | (1u << 3); }
static uint64_t pteSys(uint64_t pa) { return ((pa >> 12) << 8) | (2u << 1) | (1u << 3) | 1u; }
static uint64_t pteVid(uint64_t pa) { return ((pa >> 12) << 8) | 1u; }
enum { MAP_VID = 1, MAP_PRIV = 2, MAP_RO = 4 };  // ptMap flags: VRAM page, PTE PRIVILEGE (bit 5), READ_ONLY (bit 6)
static uint32_t mthd(uint32_t subch, uint32_t addr, uint32_t count) {
  return (1u << 29) | (count << 16) | (subch << 13) | (addr >> 2);  // NVC46F_DMA_INCR (SEC_OP INC_METHOD)
}

// FB region 1 from GET_GSP_STATIC_INFO (0xf80000-0xf406ffff) is client-owned; start well inside it.
#define VRAM_BASE  0x10000000ULL
#define VRAM_LIMIT 0xf4070000ULL
#define VA_BASE    0x40000000ULL   // PD1[2]; the server range is PD1[8]
static uint32_t gPtPool = 64;  // page-table pages for PD0s and PTs per context (each PT maps 2 MiB); nvgpud uses more

typedef struct {
  uint32_t hClient, hDevice, hSubdevice, hVas;
  Buf mmu;                 // page 0 PD3, 1 PD2, 2 PD1, 3.. pool of PD0/PT pages
  uint32_t ptUsed;
  uint64_t vaNext;
  Buf bufs[16];            // sysmem buffers owned by this context, released after the client is freed
  uint32_t nbufs;
} GpuCtx;

typedef struct {
  uint32_t hChan, hObj, chid, engineType, token, gpPut;
  uint64_t inst, userd;    // VRAM
  Buf ring;                // +0 GPFIFO (512 entries), +0x1000.. pushbuffer space
  uint64_t ringVa;
  uint32_t pbOff;
} GpuChan;

static uint64_t *ptPage(GpuCtx *c, uint32_t i) { return (uint64_t *)(c->mmu.va + (uint64_t)i * 4096); }

// Next level's page for a PDE slot, allocating from the pool on first use.
static uint64_t *ptNext(GpuCtx *c, uint64_t *slot) {
  if (!*slot) {
    if (c->ptUsed >= gPtPool + 3) { printf("page-table pool exhausted\n"); exit(1); }
    uint32_t i = c->ptUsed++;
    memset(ptPage(c, i), 0, 4096);
    *slot = pdeSys(c->mmu.pa[i]);
  }
  for (uint32_t i = 3; i < c->ptUsed; i++)
    if (((*slot >> 8) << 12) == (c->mmu.pa[i] & ~0xfffULL)) return ptPage(c, i);
  printf("PDE 0x%llx not in our pool\n", *slot); exit(1);
}

// GPU TLB + PDE-cache invalidate for our PDB (nouveau tu102_vmm_flush, done from the CPU while GSP-RM runs):
// NV_VIRTUAL_FUNCTION_PRIV_MMU_INVALIDATE_PDB (VF window 0xb80000 + 0x30a0: aperture bit 1 = SYS_MEM, addr>>12 at
// bit 4), _UPPER_PDB, then _INVALIDATE = TRIGGER | CACHE_LEVEL_UP_TO_PDE3 | ALL_VA; TRIGGER clears when done.
// Needed when a mapping adds a page table after the GPU has walked ours (attach-asm3.txt: Xid 31 at a new 2 MiB).
static int tlbInvalidate(GpuCtx *c) {
  uint64_t pdb = c->mmu.pa[0];
  wr(0xb830a0, (uint32_t)(((pdb >> 12) << 4) | (1u << 1)));
  wr(0xb830a4, (uint32_t)(pdb >> 40));
  wr(0xb830b0, 0x80000000u | (5u << 24) | 1u);
  double t0 = now();
  while (rd(0xb830b0) & 0x80000000u)
    if (now() - t0 > 2.0) { printf("  TLB invalidate timeout (0x%08x)\n", rd(0xb830b0)); return -1; }
  return 0;
}

// Map n 4 KiB pages (pa[i]) at va; flags MAP_VID for VRAM addresses, MAP_PRIV / MAP_RO. Invalidates the GPU TLBs for
// our PDB afterwards, so mappings may be added while the GPU is using the VA space.
// Small-page table for va (allocated on first use), looked up once per 2 MiB.
static uint64_t *ptFor(GpuCtx *c, uint64_t va) {
  if ((va >> 47) || ((va >> 38) & 511) || (((va >> 29) & 511) == 8)) { printf("va 0x%llx outside our range\n", va); exit(1); }
  uint64_t *pd0 = ptNext(c, &ptPage(c, 2)[(va >> 29) & 511]);
  return ptNext(c, &pd0[((va >> 21) & 255) * 2 + 1]);  // dual PDE: qword 1 = small-page table
}
static void ptMap(GpuCtx *c, uint64_t va, const uint64_t *pa, uint64_t n, int flags) {
  uint64_t *pt = NULL;
  for (uint64_t i = 0; i < n; i++, va += 4096) {
    if (!pt || !(va & 0x1fffff)) pt = ptFor(c, va);
    pt[(va >> 12) & 511] = ((flags & MAP_VID) ? pteVid(pa[i]) : pteSys(pa[i])) | ((flags & MAP_PRIV) ? 1u << 5 : 0) |
                           ((flags & MAP_RO) ? 1u << 6 : 0);
  }
  __sync_synchronize();
  tlbInvalidate(c);
}
// Map n contiguous VRAM pages from pa (no page list needed).
static void ptMapVramRange(GpuCtx *c, uint64_t va, uint64_t pa, uint64_t n, int flags) {
  uint64_t *pt = NULL;
  for (uint64_t i = 0; i < n; i++, va += 4096, pa += 4096) {
    if (!pt || !(va & 0x1fffff)) pt = ptFor(c, va);
    pt[(va >> 12) & 511] = pteVid(pa) | ((flags & MAP_PRIV) ? 1u << 5 : 0) | ((flags & MAP_RO) ? 1u << 6 : 0);
  }
  __sync_synchronize();
  tlbInvalidate(c);
}
// Clear n PTEs from va (page tables stay allocated), then invalidate.
static void ptUnmap(GpuCtx *c, uint64_t va, uint64_t n) {
  uint64_t *pt = NULL;
  for (uint64_t i = 0; i < n; i++, va += 4096) {
    if (!pt || !(va & 0x1fffff)) pt = ptFor(c, va);
    pt[(va >> 12) & 511] = 0;
  }
  __sync_synchronize();
  tlbInvalidate(c);
}

static uint64_t alignUp64(uint64_t v, uint64_t a) { return (v + a - 1) & ~(a - 1); }

static uint64_t vaAllocAligned(GpuCtx *c, uint64_t size, uint64_t align) {
  uint64_t va = alignUp64(c->vaNext, align < 0x10000 ? 0x10000 : align);
  c->vaNext = va + alignUp64(size, 0x10000);
  return va;
}
static uint64_t vaAlloc(GpuCtx *c, uint64_t size) { return vaAllocAligned(c, size, 0x10000); }

// VRAM bump allocator over FB region 1 (64 KiB granularity), shared by all contexts of this run: VRAM is per GPU.
// Nothing is returned to it; each nvgsp run starts again at VRAM_BASE.
static uint64_t gVramNext = VRAM_BASE;
static uint64_t vramAllocAligned(uint64_t size, uint64_t align) {
  uint64_t a = alignUp64(gVramNext, align < 0x10000 ? 0x10000 : align);
  gVramNext = a + alignUp64(size, 0x10000);
  if (gVramNext > VRAM_LIMIT) { printf("VRAM exhausted\n"); exit(1); }
  return a;
}
static uint64_t vramAlloc(GpuCtx *c, uint64_t size) { (void)c; return vramAllocAligned(size, 0x10000); }

// Allocate a sysmem buffer owned by the context.
static Buf *ctxBuf(GpuCtx *c, const char *name, uint64_t size, uint64_t flags) {
  if (c->nbufs >= 16) { printf("context buffer table full\n"); exit(1); }
  c->bufs[c->nbufs] = alloc(name, size, flags);
  return &c->bufs[c->nbufs++];
}

// Map a sysmem Buf at a fresh VA.
static uint64_t mapBufVa(GpuCtx *c, const Buf *b) {
  uint64_t va = vaAlloc(c, b->size);
  ptMap(c, va, b->pa, b->pages, 0);
  return va;
}

// Map existing VRAM [base, base+size) at a fresh VA aligned to align.
static uint64_t mapVramAt(GpuCtx *c, uint64_t base, uint64_t size, uint64_t align, int flags) {
  uint64_t va = vaAllocAligned(c, size, align);
  ptMapVramRange(c, va, base, (size + 4095) >> 12, flags);
  return va;
}

// Allocate VRAM and map it at a fresh VA; returns VA, *vram = physical VRAM address.
static uint64_t mapVram(GpuCtx *c, uint64_t size, uint64_t *vram) {
  *vram = vramAlloc(c, size);
  return mapVramAt(c, *vram, size, 0x10000, 0);
}

static int ctxCreate(GpuCtx *c) {
  memset(c, 0, sizeof(*c));
  static uint32_t serial;
  c->hClient = 0xc1d00000 | ((getpid() & 0xfff) << 4) | (serial++ & 0xf);
  c->hDevice = 0xde1d0000; c->hSubdevice = 0x5d1d0000; c->hVas = 0x90f10000;
  c->vaNext = VA_BASE;
  c->mmu = *ctxBuf(c, "mmu", (3 + gPtPool) * 4096ULL, 0);
  c->ptUsed = 3;
  uint64_t *pd3 = ptPage(c, 0), *pd2 = ptPage(c, 1);
  pd3[0] = pdeSys(c->mmu.pa[1]);
  pd2[0] = pdeSys(c->mmu.pa[2]);

  NV0000_ALLOC_PARAMETERS root; memset(&root, 0, sizeof(root));
  root.hClient = c->hClient; root.processID = getpid(); strcpy(root.processName, "nvgsp");
  NV0080_ALLOC_PARAMETERS dev; memset(&dev, 0, sizeof(dev));
  dev.hClientShare = c->hClient;
  NV2080_ALLOC_PARAMETERS sub = {0};
  printf("-> context: client 0x%08x, device, subdevice, VA space\n", c->hClient);
  if (rmAlloc(c->hClient, c->hClient, c->hClient, NV01_ROOT, &root, sizeof(root))) return -1;
  if (rmAlloc(c->hClient, c->hClient, c->hDevice, NV01_DEVICE_0, &dev, sizeof(dev)) ||
      rmAlloc(c->hClient, c->hDevice, c->hSubdevice, NV20_SUBDEVICE_0, &sub, sizeof(sub))) return -1;
  NV_VASPACE_ALLOCATION_PARAMETERS vas; memset(&vas, 0, sizeof(vas));
  vas.index = NV_VASPACE_ALLOCATION_INDEX_GPU_NEW;
  if (rmAlloc(c->hClient, c->hDevice, c->hVas, FERMI_VASPACE_A, &vas, sizeof(vas))) return -1;
  NV90F1_CTRL_VASPACE_COPY_SERVER_RESERVED_PDES_PARAMS cp; memset(&cp, 0, sizeof(cp));
  cp.hSubDevice = c->hSubdevice; cp.subDeviceId = 0;
  cp.pageSize = 0x20000000; cp.virtAddrLo = 0x100000000ULL; cp.virtAddrHi = 0x11fffffffULL;
  cp.numLevelsToCopy = 3;
  const uint8_t shifts[3] = {47, 38, 29};
  const uint64_t sizes[3] = {0x20, 0x1000, 0x1000};
  for (int i = 0; i < 3; i++) {
    cp.levels[i].physAddress = c->mmu.pa[i]; cp.levels[i].size = sizes[i];
    cp.levels[i].aperture = 4;  // GMMU_APERTURE_SYS_COH
    cp.levels[i].pageShift = shifts[i];
  }
  return rmControl(c->hClient, c->hVas, NV90F1_CTRL_CMD_VASPACE_COPY_SERVER_RESERVED_PDES, &cp, sizeof(cp));
}

// Freeing the client tears down channels and the VA space in GSP-RM; only then are our buffers safe to release.
static void ctxDestroy(GpuCtx *c) {
  if (!c->hClient) return;
  if (rmFree(c->hClient, c->hClient, c->hClient)) { printf("client free failed: keeping %u buffers\n", c->nbufs); return; }
  for (uint32_t i = 0; i < c->nbufs; i++) freeBuf(&c->bufs[i]);
  c->nbufs = 0;
}

// TURING_CHANNEL_GPFIFO_A on engineType with chid fixed by us; for a CE also the TURING_DMA_COPY_A object.
// priv = privileged (kernel/admin) channel, as nouveau uses for the golden-context channel.
static int chanCreate(GpuCtx *c, GpuChan *ch, uint32_t hChan, uint32_t chid, uint32_t engineType, int priv) {
  const uint32_t ceType = engineType;
  memset(ch, 0, sizeof(*ch));
  ch->hChan = hChan; ch->hObj = hChan + 1; ch->chid = chid; ch->engineType = engineType;
  ch->ring = *ctxBuf(c, "ring", 16 * 4096, 0);
  ch->ringVa = mapBufVa(c, &ch->ring);
  ch->pbOff = 0x1000;
  ch->inst = vramAlloc(c, 0x1000);
  ch->userd = vramAlloc(c, 0x1000);
  for (uint32_t o = 0; o < 0x1000; o += 4) { vramWr(ch->inst + o, 0); vramWr(ch->userd + o, 0); }

  NV2080_CTRL_CE_GET_FAULT_METHOD_BUFFER_SIZE_PARAMS mb = {0};
  if (rmControl(c->hClient, c->hSubdevice, NV2080_CTRL_CMD_CE_GET_FAULT_METHOD_BUFFER_SIZE, &mb, sizeof(mb))) return -1;
  Buf mthdbuf = *ctxBuf(c, "mthdbuf", mb.size ? mb.size : 0x1000, 1);

  NV_CHANNEL_ALLOC_PARAMS p; memset(&p, 0, sizeof(p));
  p.gpFifoOffset = ch->ringVa; p.gpFifoEntries = 512;
  p.flags = DRF_NUM(OS04, _FLAGS, _CHANNEL_USERD_INDEX_VALUE, chid % 8) |
            DRF_DEF(OS04, _FLAGS, _CHANNEL_USERD_INDEX_FIXED, _FALSE) |
            DRF_NUM(OS04, _FLAGS, _CHANNEL_USERD_INDEX_PAGE_VALUE, chid / 8) |
            DRF_DEF(OS04, _FLAGS, _CHANNEL_USERD_INDEX_PAGE_FIXED, _TRUE) |
            (priv ? DRF_DEF(OS04, _FLAGS, _PRIVILEGED_CHANNEL, _TRUE) : 0);
  p.hVASpace = c->hVas; p.engineType = engineType;
  p.instanceMem = (NV_MEMORY_DESC_PARAMS){ch->inst, 0x1000, 2 /*ADDR_FBMEM*/, 1 /*UNCACHED*/};
  p.ramfcMem = (NV_MEMORY_DESC_PARAMS){ch->inst, 0x200, 2, 1};
  p.userdMem = (NV_MEMORY_DESC_PARAMS){ch->userd, 0x200, 2, 1};
  p.mthdbufMem = (NV_MEMORY_DESC_PARAMS){mthdbuf.pa[0], mthdbuf.size, 1 /*ADDR_SYSMEM*/, 0 /*CACHED*/};
  p.internalFlags = (priv ? 1u : 0u) | (1u << 2) | (1u << 4);  // PRIVILEGE_USER/ADMIN, ERROR/ECC notifier NONE
  printf("-> channel 0x%08x chid %u engine 0x%x%s, inst 0x%llx userd 0x%llx, ring VA 0x%llx\n", hChan, chid, engineType,
         priv ? " (privileged)" : "", ch->inst, ch->userd, ch->ringVa);
  if (rmAlloc(c->hClient, c->hDevice, hChan, TURING_CHANNEL_GPFIFO_A, &p, sizeof(p))) return -1;
  printf("   instance block PDB (inst+0x200): %08x %08x (our PD3 0x%llx)\n", vramRd(ch->inst + 0x204),
         vramRd(ch->inst + 0x200), c->mmu.pa[0]);
  if (engineType != NV2080_ENGINE_TYPE_GRAPHICS) {
    NVB0B5_ALLOCATION_PARAMETERS ce = {NVB0B5_ALLOCATION_PARAMETERS_VERSION_1, ceType};
    if (rmAlloc(c->hClient, hChan, ch->hObj, TURING_DMA_COPY_A, &ce, sizeof(ce))) return -1;
  }
  NVA06F_CTRL_BIND_PARAMS bind = {engineType};
  if (rmControl(c->hClient, hChan, NVA06F_CTRL_CMD_BIND, &bind, sizeof(bind))) return -1;
  NVA06F_CTRL_GPFIFO_SCHEDULE_PARAMS sch; memset(&sch, 0, sizeof(sch)); sch.bEnable = 1;
  if (rmControl(c->hClient, hChan, NVA06F_CTRL_CMD_GPFIFO_SCHEDULE, &sch, sizeof(sch))) return -1;
  NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN_PARAMS tok = {0};
  if (rmControl(c->hClient, hChan, NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN, &tok, sizeof(tok))) return -1;
  ch->token = tok.workSubmitToken;
  return 0;
}
static int chanCreateCe(GpuCtx *c, GpuChan *ch, uint32_t hChan, uint32_t chid, uint32_t ceType) {
  return chanCreate(c, ch, hChan, chid, ceType, 0);
}

// Pushbuffer space in the ring buffer (60 KiB after the GPFIFO page; at most 4 KiB per submission). Wraps to the
// start once the GPU has fetched every queued entry (USERD GP_GET == our GP_PUT).
static uint32_t *pbBegin(GpuChan *ch) {
  if (ch->pbOff + 0x1000 > ch->ring.size) {
    double t0 = now();
    while (vramRd(ch->userd + 0x88) != ch->gpPut) {
      if (now() - t0 > 2.0) { printf("pushbuffer full: GPU stopped fetching (GP_GET %u, GP_PUT %u)\n", vramRd(ch->userd + 0x88), ch->gpPut); return NULL; }
      usleep(50);
    }
    ch->pbOff = 0x1000;
  }
  return (uint32_t *)(ch->ring.va + ch->pbOff);
}

// Queue n dwords written at pbBegin() as one GPFIFO entry and ring the doorbell.
static void chanSubmit(GpuChan *ch, uint32_t n) {
  uint64_t pbVa = ch->ringVa + ch->pbOff;
  uint32_t *gp = (uint32_t *)ch->ring.va + 2 * (ch->gpPut % 512);
  gp[0] = (uint32_t)pbVa & ~3u;                                  // GP_ENTRY0 GET
  gp[1] = (uint32_t)((pbVa >> 32) & 0xff) | (n << 10);           // GP_ENTRY1 GET_HI, LENGTH (dwords)
  ch->pbOff += (n * 4 + 0xff) & ~0xffu;
  ch->gpPut = (ch->gpPut + 1) % 512;
  __sync_synchronize();
  vramWr(ch->userd + 0x8c, ch->gpPut);                           // USERD GP_PUT
  (void)vramRd(ch->userd + 0x8c);
  wr(USERMODE_NOTIFY_CHANNEL_PENDING, ch->token);                // TURING_USERMODE_A doorbell
}

// Wait for a semaphore value in sysmem, serving GSP events meanwhile.
static int waitSem(volatile uint32_t *sem, uint32_t value, double secs) {
  double t0 = now();
  while (__atomic_load_n(sem, __ATOMIC_ACQUIRE) != value) {
    if (now() - t0 > secs) return -1;
    int r = recvRpc();
    if (r > 0) handleEvent();
    usleep(50);
  }
  return 0;
}

// CE copy of len bytes VA->VA (one line, pitch layout) followed by a one-word semaphore release.
static uint32_t ceCopy(uint32_t *pb, uint64_t srcVa, uint64_t dstVa, uint32_t len, uint64_t semVa, uint32_t payload) {
  uint32_t n = 0;
  pb[n++] = mthd(4, 0x0000, 1); pb[n++] = TURING_DMA_COPY_A;            // SET_OBJECT on subchannel 4
  pb[n++] = mthd(4, 0x0240, 3);                                          // SET_SEMAPHORE_A/B/PAYLOAD
  pb[n++] = (uint32_t)(semVa >> 32); pb[n++] = (uint32_t)semVa; pb[n++] = payload;
  pb[n++] = mthd(4, 0x0400, 8);                                          // OFFSET_IN/OUT, PITCH_IN/OUT, LINE_LENGTH, LINE_COUNT
  pb[n++] = (uint32_t)(srcVa >> 32); pb[n++] = (uint32_t)srcVa;
  pb[n++] = (uint32_t)(dstVa >> 32); pb[n++] = (uint32_t)dstVa;
  pb[n++] = len; pb[n++] = len; pb[n++] = len; pb[n++] = 1;
  pb[n++] = mthd(4, 0x0300, 1);                                          // LAUNCH_DMA
  pb[n++] = (2u << 0) | (1u << 2) | (1u << 3) | (1u << 7) | (1u << 8);   // NON_PIPELINED, FLUSH, ONE_WORD sem, PITCH/PITCH, VIRTUAL
  return n;
}

// ---------------------------------------------------------------- M4: GR context buffers, golden context, compute
// GSP-client GR flow (kernel_graphics_object.c kgrobjPromoteContext / kernel_graphics_context.c; nouveau r535 gr.c):
// the client allocates the GR context buffers and "promotes" them to GSP-RM with NV2080_CTRL_CMD_GPU_PROMOTE_CTX
// (PA to initialise, VA to bind). Global buffers are allocated once; a golden context is captured by allocating the
// 3D class on a privileged channel. Sizes come from the internal NV2080_CTRL_CMD_INTERNAL_STATIC_KGR_GET_CONTEXT_
// BUFFERS_INFO control on GSP-RM's internal client.
typedef struct { uint16_t id; uint8_t eng, global, init, ro; uint32_t size, align; uint64_t vram; const char *name; } GrBuf;
static GrBuf gGr[] = {  // nouveau's r535 table: id, engine-info index, global, initialise PA, read-only
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_MAIN, 0x00, 0, 1, 0, 0, 0, 0, "MAIN"},
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_PATCH, 0x10, 0, 1, 0, 0, 0, 0, "PATCH"},
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_BUFFER_BUNDLE_CB, 0x11, 1, 0, 0, 0, 0, 0, "BUNDLE_CB"},
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_PAGEPOOL, 0x12, 1, 0, 0, 0, 0, 0, "PAGEPOOL"},
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_ATTRIBUTE_CB, 0x13, 1, 0, 0, 0, 0, 0, "ATTRIBUTE_CB"},
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_RTV_CB_GLOBAL, 0x14, 1, 0, 0, 0, 0, 0, "RTV_CB_GLOBAL"},
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_FECS_EVENT, 0x17, 1, 1, 0, 0, 0, 0, "FECS_EVENT"},
  {NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_PRIV_ACCESS_MAP, 0x18, 1, 1, 1, 0, 0, 0, "PRIV_ACCESS_MAP"},
};
#define NGR (sizeof(gGr) / sizeof(gGr[0]))
// The golden context and the global buffers are once per GSP-RM boot: GSP-RM rejects re-initialising them
// (status 0x1f). nvgsp records them in the state file ("gr ..." line) and later runs reuse them.
static int gGoldenDone;
static int gSlotPad = 1;     // back each context buffer's whole 64 KiB VA slot with VRAM (overruns land in our memory)
static int gGoldenRetry;     // golden failed earlier this GSP boot: FECS_EVENT/PAM already registered at known PAs
static uint32_t gMainRmSize;  // MAIN size as RM reports it (image only, without the subcontext headers)
static int gMainPromoteRm;    // experiment: back + map MAIN with headers, but promote RM's image size (as old goldens)

static int grFetchInfo(void) {
  static GspStaticConfigInfo sci;
  memset(&sci, 0, sizeof(sci));
  if (sendRpc(FN_GET_GSP_STATIC_INFO, &sci, sizeof(sci)) || waitRpc(FN_GET_GSP_STATIC_INFO, 5.0) || replyHdr()->rpc_result) return -1;
  memcpy(&sci, replyData(), sizeof(sci));
  static NV2080_CTRL_INTERNAL_STATIC_KGR_GET_CONTEXT_BUFFERS_INFO_PARAMS info;
  memset(&info, 0, sizeof(info));
  printf("-> GR context buffer sizes (internal client 0x%08x subdevice 0x%08x)\n", sci.hInternalClient, sci.hInternalSubdevice);
  if (rmControl(sci.hInternalClient, sci.hInternalSubdevice, NV2080_CTRL_CMD_INTERNAL_STATIC_KGR_GET_CONTEXT_BUFFERS_INFO,
                &info, sizeof(info))) return -1;
  for (unsigned i = 0; i < NGR; i++) {
    gGr[i].size = info.engineContextBuffersInfo[0].engine[gGr[i].eng].size;
    gGr[i].align = info.engineContextBuffersInfo[0].engine[gGr[i].eng].alignment;
    uint32_t rmSize = gGr[i].size;
    // MAIN also holds the per-VEID (subcontext) context headers after the image: 4 KiB aligned, 4 KiB x max subcontexts
    // (64 on Turing) - kgraphicsGetMainCtxBufferSize / nouveau r535_gr_get_ctxbuf_info. Without them the headers of
    // VEIDs past the 64 KiB slot overlap PATCH/BUNDLE_CB/PAGEPOOL (GPC0 stuck quiescent after the first ctx load).
    if (gGr[i].id == NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_MAIN && rmSize) {
      gMainRmSize = rmSize;
      gGr[i].size = (uint32_t)alignUp64(rmSize, 0x1000) + 64 * 0x1000;
    }
    printf("   %-16s size 0x%06x align 0x%x%s%s", gGr[i].name, gGr[i].size, gGr[i].align, gGr[i].global ? " global" : "",
           gGr[i].init ? " init" : "");
    if (gGr[i].size != rmSize) printf(" (RM image 0x%06x + 64 subcontext headers)", rmSize);
    printf("\n");
  }
  return 0;
}

// Zero VRAM through PRAMIN (one register write per dword; ~1 MiB/s is fine for context buffers).
static void vramZero(uint64_t addr, uint64_t size) {
  for (uint64_t o = 0; o < size; o += 4) vramWr(addr + o, 0);
}

// Alignments as nouveau's r535_gr_get_ctxbuf_info: page = 2 MiB / 64 KiB / 4 KiB by size; the buffer's physical
// alignment is that page (at least RM's alignment); its VA alignment too, except ATTRIBUTE_CB, which RM maps at a VA
// aligned to its size rounded up to a power of two (globalCtxBuffersInfo.bSizeAligned, kernel_graphics.c).
static uint64_t grPageAlign(uint64_t size) { return size >= (1u << 21) ? 1u << 21 : size >= (1u << 16) ? 1u << 16 : 1u << 12; }
static uint64_t grPaAlign(const GrBuf *g) { uint64_t a = grPageAlign(g->size); return g->align > a ? g->align : a; }
static uint64_t grVaAlign(const GrBuf *g) {
  if (g->id != NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_ATTRIBUTE_CB) return grPageAlign(g->size);
  uint64_t a = 0x1000;
  while (a < g->size) a <<= 1;
  return a;
}

// r535_gr_promote_ctx: golden = also allocate the global buffers (first time); per-channel buffers always.
// Buffers RM initialises (MAIN, PATCH, FECS_EVENT, PRIV_ACCESS_MAP) are zero-filled first, as nouveau does.
static int grPromote(GpuCtx *c, GpuChan *ch, int golden) {
  static NV2080_CTRL_GPU_PROMOTE_CTX_PARAMS p;
  memset(&p, 0, sizeof(p));
  p.engineType = NV2080_ENGINE_TYPE_GRAPHICS; p.hChanClient = c->hClient; p.hObject = ch->hChan;
  for (unsigned i = 0; i < NGR; i++) {
    GrBuf *g = &gGr[i];
    if (!g->size) continue;
    NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ENTRY *e = &p.promoteEntry[p.entryCount];
    int alloc = golden || !g->global;
    uint64_t vram;
    e->bufferId = g->id;
    e->bInitialize = g->init && alloc;
    uint64_t mapSize = gSlotPad ? alignUp64(g->size, 0x10000) : g->size;
    if (alloc && gGoldenRetry && g->global && g->init) {
      // GSP-RM already holds this global buffer's PA from the failed golden attempt: reuse, do not re-initialise.
      vram = g->vram; e->bInitialize = 0;
      if (g->id == NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_PRIV_ACCESS_MAP) e->bNonmapped = 1;
    } else if (alloc) {
      vram = vramAllocAligned(mapSize, grPaAlign(g));
      if (g->init) vramZero(vram, g->size);
      if (g->global) g->vram = vram;
      if (g->id == NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_PRIV_ACCESS_MAP) e->bNonmapped = 1;
    } else {
      vram = g->vram;
    }
    if (!e->bNonmapped) e->gpuVirtAddr = mapVramAt(c, vram, mapSize, grVaAlign(g), MAP_PRIV | (g->ro ? MAP_RO : 0));
    if (e->bInitialize) { e->gpuPhysAddr = vram; e->size = g->size; e->physAttr = 4; }  // VIDMEM, GPU_CACHEABLE_NO
    if (e->bInitialize && gMainPromoteRm && g->id == NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_MAIN) e->size = gMainRmSize;
    printf("   promote %-16s pa 0x%09llx va 0x%010llx%s%s\n", g->name, vram, e->gpuVirtAddr, e->bInitialize ? " init" : "",
           e->bNonmapped ? " nonmapped" : "");
    p.entryCount++;
  }
  return rmControl(c->hClient, c->hSubdevice, NV2080_CTRL_CMD_GPU_PROMOTE_CTX, &p, sizeof(p));
}

// Golden context: privileged GR channel in a throwaway context, all buffers promoted, then TURING_A (3D) allocated so
// GSP-RM captures the golden image (r535_gr_oneinit). The global buffers stay in VRAM for later channels.
static int grGolden(void) {
  GpuCtx c; GpuChan ch;
  int rc = -1;
  printf("-> golden context\n");
  if (ctxCreate(&c) || chanCreate(&c, &ch, 0xcafe0010, 16, NV2080_ENGINE_TYPE_GRAPHICS, 1) || grPromote(&c, &ch, 1)) goto out;
  if (rmAlloc(c.hClient, ch.hChan, 0xcafe0097, TURING_A, NULL, 0)) goto out;
  printf("   golden done; PD1[8] (GSP server range) = 0x%llx\n", ptPage(&c, 2)[8]);
  {
    FILE *f = fopen(kStateFile, "a");
    if (f) {
      fprintf(f, "gr %llu", (unsigned long long)gVramNext);
      for (unsigned i = 0; i < NGR; i++) fprintf(f, " %llu", (unsigned long long)gGr[i].vram);
      fprintf(f, "\n");
      fclose(f);
    }
  }
  gGoldenDone = 1;
  rc = 0;
out:
  ctxDestroy(&c);
  return rc;
}

// Multi-word QMD field setter: bits [hi:lo] of the 2048-bit QMD.
static void mw(uint32_t *q, unsigned hi, unsigned lo, uint64_t v) {
  for (unsigned b = lo; b <= hi; b++) {
    uint32_t bit = (uint32_t)((v >> (b - lo)) & 1);
    q[b / 32] = (q[b / 32] & ~(1u << (b % 32))) | (bit << (b % 32));
  }
}

// A compute launch: grid and block dimensions, shared memory bytes per CTA, registers per thread (REGISTER_COUNT_V),
// CTA barriers used, kernel parameters (copied to c[0x0][0x160..]).
typedef struct {
  const char *name;
  const uint64_t *code; size_t codeBytes;
  uint32_t grid[3], block[3];
  uint32_t smem, regs, barriers;
  const void *params; uint32_t paramBytes;
} GrKernel;

// SM shared-memory carve-out code for the QMD SM_CONFIG fields (Mesa gv100_sm_config_smem_size): 8/16/32/64 KiB
// -> KiB / 4 + 1. Turing's maximum is 64 KiB.
static uint32_t smConfigSmem(uint32_t bytes) {
  uint32_t kib = bytes > 32768 ? 64 : bytes > 16384 ? 32 : bytes > 8192 ? 16 : 8;
  return kib / 4 + 1;
}

// TURING_COMPUTE_A QMD v02_03 (clc5c0qmd.h): grid/block/shared memory/barriers from k, constant buffer 0, one-word
// release semaphore.
static void qmdBuildEx(uint32_t *q, uint64_t prog, uint64_t cb0, uint32_t cb0Size, const GrKernel *k, uint64_t sem,
                       uint32_t payload) {
  memset(q, 0, 256);
  mw(q, 579, 576, 3); mw(q, 583, 580, 2);              // QMD_VERSION 3, QMD_MAJOR_VERSION 2
  mw(q, 133, 128, 0x3f);                                // QMD_GROUP_ID
  mw(q, 134, 134, 1);                                   // SM_GLOBAL_CACHING_ENABLE
  mw(q, 191, 186, 0x3f);                                // INVALIDATE_* texture/sampler/data/shader data/instr/const
  mw(q, 366, 366, 1);                                   // RELEASE_MEMBAR_TYPE FE_SYSMEMBAR
  mw(q, 369, 368, 1);                                   // CWD_MEMBAR_TYPE L1_SYSMEMBAR
  mw(q, 378, 378, 1);                                   // API_VISIBLE_CALL_LIMIT NO_CHECK
  mw(q, 415, 384, k->grid[0]); mw(q, 431, 416, k->grid[1]); mw(q, 463, 448, k->grid[2]);  // CTA_RASTER_WIDTH/HEIGHT/DEPTH
  mw(q, 561, 544, alignUp64(k->smem, 256));             // SHARED_MEMORY_SIZE (bytes per CTA)
  mw(q, 568, 562, smConfigSmem(8192));                  // MIN_SM_CONFIG_SHARED_MEM_SIZE
  mw(q, 575, 569, smConfigSmem(65536));                 // MAX_SM_CONFIG_SHARED_MEM_SIZE
  mw(q, 663, 657, smConfigSmem(k->smem));               // TARGET_SM_CONFIG_SHARED_MEM_SIZE
  mw(q, 607, 592, k->block[0]); mw(q, 623, 608, k->block[1]); mw(q, 639, 624, k->block[2]);  // CTA_THREAD_DIMENSION0..2
  mw(q, 640, 640, 1);                                   // CONSTANT_BUFFER_VALID(0)
  mw(q, 656, 648, k->regs);                             // REGISTER_COUNT_V
  mw(q, 959, 955, k->barriers);                         // BARRIER_COUNT
  mw(q, 138, 138, 1);                                   // SEMAPHORE_RELEASE_ENABLE0
  mw(q, 767, 736, (uint32_t)sem); mw(q, 775, 768, (sem >> 32) & 0xff);  // RELEASE0_ADDRESS
  mw(q, 799, 799, 1);                                   // RELEASE0_STRUCTURE_SIZE ONE_WORD
  mw(q, 831, 800, payload);                             // RELEASE0_PAYLOAD
  mw(q, 1055, 1024, (uint32_t)cb0); mw(q, 1072, 1056, (cb0 >> 32) & 0x1ffff);  // CONSTANT_BUFFER_ADDR(0)
  mw(q, 1074, 1074, 1);                                 // CONSTANT_BUFFER_INVALIDATE(0)
  mw(q, 1087, 1075, cb0Size >> 4);                      // CONSTANT_BUFFER_SIZE_SHIFTED4(0)
  mw(q, 1567, 1536, (uint32_t)prog); mw(q, 1584, 1568, (prog >> 32) & 0x1ffff);  // PROGRAM_ADDRESS
}

// The first launches' QMD: a 1x1x1 grid of threads x 1 x 1 (bit-identical to the QMD that ran on 2026-11-08).
static void qmdBuild(uint32_t *q, uint64_t prog, uint64_t cb0, uint32_t cb0Size, uint32_t threads, uint64_t sem, uint32_t payload) {
  GrKernel k = {0};
  k.grid[0] = k.grid[1] = k.grid[2] = 1;
  k.block[0] = threads; k.block[1] = k.block[2] = 1;
  k.regs = 16;
  qmdBuildEx(q, prog, cb0, cb0Size, &k, sem, payload);
}

// ---- General dispatch: any grid / block / shared memory, parameters, data in a sysmem arena or VRAM ----

// One NVBoot DMA buffer mapped once into the GPU VA space and carved into GPU-visible pieces (code, constant buffers,
// QMDs, semaphores, data). Keeps the per-context buffer table small.
typedef struct { uint8_t *cpu; uint64_t va, size, off; } Arena;
static void arenaInit(GpuCtx *c, Arena *a, uint64_t size) {
  Buf *b = ctxBuf(c, "arena", size, 0);
  a->cpu = b->va; a->size = b->size; a->off = 0;
  a->va = mapBufVa(c, b);
  memset(a->cpu, 0, a->size);
}
static void *arenaAlloc(Arena *a, uint64_t size, uint64_t align, uint64_t *va) {
  uint64_t o = alignUp64(a->off, align);
  if (o + size > a->size) { printf("arena exhausted (0x%llx + 0x%llx > 0x%llx)\n", o, size, a->size); exit(1); }
  a->off = o + size;
  *va = a->va + o;
  return a->cpu + o;
}

// Methods for one compute launch: SET_OBJECT, shader local memory (tlsVa), shared/local windows, SEND_PCAS_A = QMD >> 8,
// SEND_SIGNALING_PCAS_B INVALIDATE | SCHEDULE. The QMD's release semaphore signals completion. Returns dwords written.
static uint32_t grEmitLaunch(uint32_t *pb, uint64_t tlsVa, uint64_t qmdVa) {
  uint32_t n = 0;
  const uint32_t S = 1;                                        // compute on subchannel 1
  pb[n++] = mthd(S, 0x0000, 1); pb[n++] = TURING_COMPUTE_A;    // SET_OBJECT
  pb[n++] = mthd(S, 0x0790, 2); pb[n++] = (uint32_t)(tlsVa >> 32); pb[n++] = (uint32_t)tlsVa;  // SET_SHADER_LOCAL_MEMORY_A/B
  pb[n++] = mthd(S, 0x02e4, 3); pb[n++] = 0; pb[n++] = 0x8000; pb[n++] = 0xff;  // ..._NON_THROTTLED_A/B/C (32 KiB/SM)
  pb[n++] = mthd(S, 0x02a0, 2); pb[n++] = 0; pb[n++] = 0xfe000000;  // SET_SHADER_SHARED_MEMORY_WINDOW
  pb[n++] = mthd(S, 0x07b0, 2); pb[n++] = 0; pb[n++] = 0xff000000;  // SET_SHADER_LOCAL_MEMORY_WINDOW
  pb[n++] = mthd(S, 0x02b4, 1); pb[n++] = (uint32_t)(qmdVa >> 8);   // SEND_PCAS_A (QMD address >> 8)
  pb[n++] = mthd(S, 0x02bc, 1); pb[n++] = 3;                        // SEND_SIGNALING_PCAS_B INVALIDATE | SCHEDULE
  return n;
}

// Host semaphore acquire (NVC46F_SEM_*): the channel waits until the 32-bit word at va is >= payload, compared
// circularly (ACQ_CIRC_GEQ). Lets one channel's work wait for another's. Returns dwords written.
static uint32_t hostAcquireGeq(uint32_t *pb, uint64_t va, uint32_t payload) {
  uint32_t n = 0;
  pb[n++] = mthd(0, 0x005c, 5);                                     // SEM_ADDR_LO/HI, PAYLOAD_LO/HI, EXECUTE
  pb[n++] = (uint32_t)va; pb[n++] = (uint32_t)(va >> 32) & 0xff; pb[n++] = payload; pb[n++] = 0;
  pb[n++] = 3;                                                      // OPERATION_ACQ_CIRC_GEQ, 32-bit, no TSG switch
  return n;
}

// Push one compute launch on ch (see grEmitLaunch).
static int grSubmitQmd(GpuChan *ch, uint64_t tlsVa, uint64_t qmdVa) {
  uint32_t *pb = pbBegin(ch);
  if (!pb) return -1;
  chanSubmit(ch, grEmitLaunch(pb, tlsVa, qmdVa));
  return 0;
}

// Launch k on the compute channel and wait for its QMD release. Constant bank 0 follows CUDA's sm_7x layout:
// 0x0/0x4/0x8 ntid (block), 0xc/0x10/0x14 nctaid (grid), 0x28 stack pointer, parameters from 0x160.
static uint32_t gPayload = 0x10000;
static int grDispatch(GpuChan *ch, Arena *a, uint64_t tlsVa, const GrKernel *k, double *ms) {
  const uint32_t CB0 = 0x400;
  if (0x160 + k->paramBytes > CB0) { printf("%s: parameters too big\n", k->name); return -1; }
  uint64_t codeVa, cbVa, qmdVa, semVa;
  memcpy(arenaAlloc(a, alignUp64(k->codeBytes, 256), 256, &codeVa), k->code, k->codeBytes);
  uint32_t *cb0 = arenaAlloc(a, CB0, 256, &cbVa);
  memset(cb0, 0, CB0);
  for (int i = 0; i < 3; i++) { cb0[i] = k->block[i]; cb0[3 + i] = k->grid[i]; }
  cb0[0x28 / 4] = 0x00fffff0;
  if (k->paramBytes) memcpy((uint8_t *)cb0 + 0x160, k->params, k->paramBytes);
  uint32_t *qmd = arenaAlloc(a, 256, 256, &qmdVa);
  volatile uint32_t *sem = arenaAlloc(a, 16, 16, &semVa);
  *sem = 0;
  const uint32_t payload = ++gPayload;
  qmdBuildEx(qmd, codeVa, cbVa, CB0, k, semVa, payload);
  __sync_synchronize();

  double t0 = now();
  int ok = grSubmitQmd(ch, tlsVa, qmdVa) == 0 && waitSem(sem, payload, 5.0) == 0;
  *ms = (now() - t0) * 1000;
  printf("-> %-30s grid %ux%ux%u block %ux%ux%u smem %u: %s in %.2f ms\n", k->name, k->grid[0], k->grid[1], k->grid[2],
         k->block[0], k->block[1], k->block[2], k->smem, ok ? "completed" : "TIMEOUT", *ms);
  return ok ? 0 : -1;
}

// Read-only snapshot of the GR engine and its FECS/GPCCS falcons. FIFO offsets from dev_fifo.ref.txt; the FECS/GPCCS
// offsets are the ones nouveau uses (not in the public Turing manuals): falcon at 0x409000 / 0x41a000, FECS ctxsw
// mailboxes 0x409800 + 4i, current / new context 0x409b00 / 0x409b04, FECS host interrupt status 0x409c18.
static void grDump(const char *when) {
  uint32_t es = rd(0x2640);  // NV_PFIFO_ENGINE_STATUS(0) = GRAPHICS
  static const char *cs[8] = {"invalid", "valid", "?2", "?3", "?4", "ctxsw-load", "ctxsw-save", "ctxsw-switch"};
  printf("   [%s] GR ENGINE_STATUS 0x%08x: %s %u, ctx %s, next %u, faulted %u, %s; debug 0x%08x; PGRAPH_STATUS 0x%08x\n",
         when, es, (es >> 12) & 1 ? "tsg" : "chid", es & 0xfff, cs[(es >> 13) & 7], (es >> 16) & 0xfff, (es >> 30) & 1,
         (es >> 31) ? "busy" : "idle", rd(0x2644), rd(0x400700));
  printf("     FECS cur_ctx 0x%08x new_ctx 0x%08x host_int 0x%08x irqstat 0x%08x mbox0 0x%08x mbox1 0x%08x cpuctl 0x%08x\n",
         rd(0x409b00), rd(0x409b04), rd(0x409c18), rd(0x409008), rd(0x409040), rd(0x409044), rd(0x409100));
  printf("     FECS ctxsw mailbox 0-15:");
  for (int i = 0; i < 16; i++) printf(" %08x", rd(0x409800 + 4 * i));
  printf("\n     GPCCS irqstat 0x%08x mbox0 0x%08x mbox1 0x%08x cpuctl 0x%08x\n", rd(0x41a008), rd(0x41a040), rd(0x41a044),
         rd(0x41a100));
  // NV_PGRAPH_ACTIVITY0-4 (pri_eng.ref.txt): 3-bit unit states 0 empty 1 active 2 paused 3 quiescent 4 preempted
  // 5 stalled 6 faulted 7 halted. 0: PD PDB SCC RASTWOD SSYNC CWD SKED; 1 (from bit 6): MEMFMT SEMAPHORE FUNNEL FECONST
  // TPCMGR; 2/3: BE0-15; 4: GPC0-5. STATUS1/STATUS2: per-GPC / per-BE busy bits.
  static const char *u0[7] = {"PD", "PDB", "SCC", "RASTWOD", "SSYNC", "CWD", "SKED"};
  static const char *u1[5] = {"MEMFMT", "SEMAPHORE", "FUNNEL", "FECONST", "TPCMGR"};
  static const char *st[8] = {"empty", "active", "paused", "quiescent", "preempted", "stalled", "faulted", "halted"};
  uint32_t a0 = rd(0x400380), a1 = rd(0x400384), a4 = rd(0x400390);
  printf("     ACTIVITY0-4 %08x %08x %08x %08x %08x, STATUS1 (GPC) 0x%x, STATUS2 (BE) 0x%x, PGRAPH ENGINE_STATUS 0x%x:", a0, a1,
         rd(0x400388), rd(0x40038c), a4, rd(0x400604), rd(0x400608), rd(0x40060c));
  for (int i = 0; i < 7; i++) if ((a0 >> (3 * i)) & 7) printf(" %s=%s", u0[i], st[(a0 >> (3 * i)) & 7]);
  for (int i = 0; i < 5; i++) if ((a1 >> (6 + 3 * i)) & 7) printf(" %s=%s", u1[i], st[(a1 >> (6 + 3 * i)) & 7]);
  for (int i = 0; i < 6; i++) if ((a4 >> (3 * i)) & 7) printf(" GPC%d=%s", i, st[(a4 >> (3 * i)) & 7]);
  printf("\n");
}

// One process at a time talks to GSP-RM's queues (nvgsp boot/attach or nvgpud): an exclusive flock held until exit.
static int gspLock(void) {
  static int fd = -1;
  if (fd >= 0) return 0;
  fd = open("build/nvgsp/gsp.lock", O_RDWR | O_CREAT, 0644);
  if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB)) {
    printf("another process (nvgsp or nvgpud) is talking to GSP-RM (build/nvgsp/gsp.lock)\n");
    if (fd >= 0) close(fd);
    fd = -1;
    return -1;
  }
  return 0;
}

// Open NVBoot's root-only user client (BAR0, DMA buffers) and read PMC_BOOT_0.
static int gspOpen(void) {
  io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVBoot"));
  if (!svc) { fprintf(stderr, "NVBoot service not found (kext not loaded, or nvboot=1 not in boot-args)\n"); return -1; }
  kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &gConn);
  if (kr != KERN_SUCCESS) { fprintf(stderr, "IOServiceOpen failed 0x%x (run with sudo)\n", kr); return -1; }

  gBoot0 = rd(PMC_BOOT_0);
  return 0;
}

// Attach to the GSP-RM this boot's nvgsp boot left running: read build/nvgsp/state.txt (queues, golden context
// buffers), check it is from this boot, rebuild the queue handle. Returns 0 when attached.
static int gspAttach(void) {
  if (gspLock()) return 1;
  FILE *f = fopen(kStateFile, "r");
  if (!f) { printf("no %s: GSP-RM was not booted by nvgsp this power cycle\n", kStateFile); return 1; }
  unsigned long long bt; unsigned qid, pt, cq, sq;
  int n = fscanf(f, "boottime %llu queue %u pt %u cmd %u stat %u", &bt, &qid, &pt, &cq, &sq);
  char line[512];
  while (fgets(line, sizeof(line), f)) {
    unsigned long long v[1 + NGR];
    if (sscanf(line, "gr %llu %llu %llu %llu %llu %llu %llu %llu %llu", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &v[6],
               &v[7], &v[8]) == 1 + NGR) {
      gVramNext = v[0];
      for (unsigned i = 0; i < NGR; i++) gGr[i].vram = v[1 + i];
      gGoldenDone = 1;
    }
  }
  fclose(f);
  if (n != 5) { printf("bad state file\n"); return 1; }
  if (bt != bootTime()) { printf("state file is from another boot; boot GSP-RM first\n"); return 1; }
  if (!riscvActive()) { dumpState("GSP RISC-V not running"); return 1; }
  Buf q = mapBuf(qid, "queues");
  if (attachQueues(q.va, pt, cq, sq)) return 1;
  return 0;
}

// Boot GSP-RM (once per power cycle; needs NVBoot's FWSEC-FRTS from this boot). dry = allocate + lay out + queue
// the init RPCs only, no falcon writes. Writes build/nvgsp/state.txt on success.
static int gspBoot(int dry) {
  if (gspLock()) return 1;
  uint32_t wpr2Lo = (rd(WPR2_LO) >> 4) & 0xfffffff, wpr2Hi = (rd(WPR2_HI) >> 4) & 0xfffffff;
  printf("BOOT_0 0x%08x GFW 0x%02x WPR2 lo 0x%x hi 0x%x RISC-V active %d\n", gBoot0, rd(GFW_BOOT) & 0xff, wpr2Lo, wpr2Hi, riscvActive());
  if (gBoot0 == 0xffffffff) { printf("GPU not responding\n"); return 1; }
  if (!wpr2Hi) { printf("WPR2 not up: stage 1 (NVBoot FWSEC-FRTS) has not run this boot\n"); return 1; }
  if (riscvActive()) { printf("GSP RISC-V already running (GSP-RM already booted, or left over from Linux): cold boot first\n"); return 1; }

  // Firmware (linux-firmware 570.144; TU117 uses tu116 Booter and tu102 GSP image/bootloader per WHENCE).
  size_t gspLen, blLen, bootLen;
  uint8_t *gsp = readFile(FW "tu102/gsp/gsp-570.144.bin", &gspLen);
  uint8_t *bl = readFile(FW "tu102/gsp/bootloader-570.144.bin", &blLen);
  uint8_t *booter = readFile(FW "tu116/gsp/booter_load-570.144.bin", &bootLen);
  uint64_t imgSize, sigSize;
  const uint8_t *img = elfSection(gsp, gspLen, ".fwimage", &imgSize);
  const uint8_t *sig = elfSection(gsp, gspLen, ".fwsignature_tu11x", &sigSize);
  // bootloader: nvfw bin header {magic, ver, size, header_off, data_off, data_size} -> RM_RISCV_UCODE_DESC
  if (u32(bl, 0) != 0x10de || u32(booter, 0) != 0x10de) { printf("bad nvfw header\n"); return 1; }
  uint32_t blDesc = u32(bl, 12), blData = u32(bl, 16), blSize = u32(bl, 20);
  uint32_t appVersion = u32(bl, blDesc + 7 * 4), monCodeOff = u32(bl, blDesc + 12 * 4), monDataOff = u32(bl, blDesc + 10 * 4),
           manifestOff = u32(bl, blDesc + 8 * 4);
  printf("fwimage 0x%llx bytes, signature 0x%llx, bootloader 0x%x (appVersion %u)\n", imgSize, sigSize, blSize, appVersion);

  // ---- FB layout (kgspCalculateFbLayout_TU102), no WPR end margin on a first boot
  uint32_t lmr = rd(LOCAL_MEMORY_RANGE);
  uint64_t fb = (uint64_t)((lmr >> 4) & 0x3f) << ((lmr & 0xf) + 20);
  GspFwWprMeta m = {0};
  m.fbSize = fb;
  uint32_t vga = rd(VGA_WORKSPACE);
  m.vgaWorkspaceOffset = ((vga >> 3) & 1) ? (uint64_t)(vga >> 8) << 16 : fb - 0x100000;
  if (m.vgaWorkspaceOffset < fb - 0x100000) m.vgaWorkspaceOffset = fb - 0x20000;
  m.vgaWorkspaceSize = fb - m.vgaWorkspaceOffset;
  m.sizeOfRadix3Elf = imgSize;
  m.gspFwWprEnd = alignDown(m.vgaWorkspaceOffset, 0x20000);
  m.frtsSize = 0x100000;
  m.frtsOffset = m.gspFwWprEnd - m.frtsSize;
  m.sizeOfBootloader = blSize;
  m.bootBinOffset = alignDown(m.frtsOffset - blSize, 0x1000);
  m.gspFwOffset = alignDown(m.bootBinOffset - imgSize, 0x10000);
  const uint64_t MB = 1 << 20;
  uint64_t nonWpr = MB, metaSz = MB, post = alignUp(fb - m.gspFwOffset, MB);
  uint64_t heap = 8 * MB + alignUp((96 << 10) * ((fb + (1ULL << 30) - 1) >> 30), MB) + alignUp((48 << 10) * 2048ULL, MB);
  uint64_t maxMB = 256, scrubMB = (256 * MB - (metaSz + nonWpr + post)) >> 20;
  if (scrubMB < maxMB) maxMB = scrubMB;
  if (heap < 64 * MB) heap = 64 * MB;
  if (heap > maxMB * MB) heap = maxMB * MB;
  m.gspFwHeapOffset = alignDown(m.gspFwOffset - heap, MB);
  m.gspFwHeapSize = alignDown(m.gspFwOffset - m.gspFwHeapOffset, MB);
  m.gspFwWprStart = m.gspFwHeapOffset - metaSz;
  m.nonWprHeapSize = nonWpr;
  m.nonWprHeapOffset = m.gspFwWprStart - nonWpr;
  m.gspFwRsvdStart = m.nonWprHeapOffset;
  m.bootloaderCodeOffset = monCodeOff; m.bootloaderDataOffset = monDataOff; m.bootloaderManifestOffset = manifestOff;
  m.revision = 1; m.magic = 0xdc3aae21371a60b3ULL;
  printf("layout: fb 0x%llx vga 0x%llx wprEnd 0x%llx frts 0x%llx boot 0x%llx fw 0x%llx heap 0x%llx+0x%llx wprStart 0x%llx nonWpr 0x%llx\n",
         m.fbSize, m.vgaWorkspaceOffset, m.gspFwWprEnd, m.frtsOffset, m.bootBinOffset, m.gspFwOffset, m.gspFwHeapOffset,
         m.gspFwHeapSize, m.gspFwWprStart, m.nonWprHeapOffset);
  if ((m.frtsOffset >> 12) != wpr2Lo) {
    printf("FRTS offset 0x%llx does not match WPR2 lo 0x%x (4K units) - layout mismatch, aborting\n", m.frtsOffset, wpr2Lo);
    return 1;
  }

  // ---- sysmem buffers
  printf("allocating DMA buffers:\n");
  // radix3 (kgspCreateRadix3): levels 0..2 page tables, then data pages
  uint64_t lvl[4], off[4] = {0};
  lvl[3] = (imgSize + 4095) >> 12;
  for (int i = 3; i > 0; i--) lvl[i - 1] = ((lvl[i] - 1) >> 9) + 1;
  for (int i = 1; i < 4; i++) off[i] = off[i - 1] + lvl[i - 1];
  if (lvl[0] != 1) { printf("radix3 too big\n"); return 1; }
  Buf rad = alloc("radix3", (off[3] + lvl[3]) << 12, 0);
  for (int i = 0; i < 3; i++)
    for (uint64_t j = 0; j < lvl[i + 1]; j++) ((uint64_t *)(rad.va + (off[i] << 12)))[j] = rad.pa[off[i + 1] + j];
  memcpy(rad.va + (off[3] << 12), img, imgSize);
  Buf sigB = alloc("sig", alignUp(sigSize, 256), 1);
  memcpy(sigB.va, sig, sigSize);
  Buf blB = alloc("boot", alignUp(blSize, 0x1000), 1);
  memcpy(blB.va, bl + blData, blSize);
  Buf meta = alloc("wprmeta", 0x1000, 3);
  gLibosArgs = alloc("libos", 0x1000, 3);
  Buf rmArgs = alloc("rmargs", 0x1000, 3);
  static const char *logIds[] = {"LOGINIT", "LOGINTR", "LOGRM", "LOGMNOC"};  // libos2: no LOGKRNL
  Buf logs[4];
  for (int i = 0; i < 4; i++) {
    logs[i] = alloc(logIds[i], 0x10000, 1);
    for (uint64_t p = 0; p < logs[i].pages; p++) ((uint64_t *)logs[i].va)[1 + p] = logs[i].pa[p];
  }
  // queues: page table page + 256K command queue + 256K status queue
  const uint32_t cmdQ = 0x40000, statQ = 0x40000;
  uint32_t ptes = (cmdQ + statQ) >> 12; ptes += (ptes * 8 + 4095) / 4096;
  uint32_t ptSize = (uint32_t)alignUp(ptes * 8, 4096);
  Buf q = alloc("queues", ptSize + cmdQ + statQ, 0);
  for (uint32_t i = 0; i < ptes; i++) ((uint64_t *)q.va)[i] = q.pa[i];

  m.sysmemAddrOfRadix3Elf = rad.pa[0];
  m.sysmemAddrOfBootloader = blB.pa[0];
  m.sysmemAddrOfSignature = sigB.pa[0]; m.sizeOfSignature = sigB.size;
  memcpy(meta.va, &m, sizeof(m));

  LibosMemoryRegionInitArgument *la = (LibosMemoryRegionInitArgument *)gLibosArgs.va;
  for (int i = 0; i < 4; i++) la[i] = (LibosMemoryRegionInitArgument){id8(logIds[i]), logs[i].pa[0], logs[i].size, 1, 1};
  la[4] = (LibosMemoryRegionInitArgument){id8("RMARGS"), rmArgs.pa[0], rmArgs.size, 1, 1};

  GSP_ARGUMENTS_CACHED *ga = (GSP_ARGUMENTS_CACHED *)rmArgs.va;
  ga->mq.sharedMemPhysAddr = q.pa[0]; ga->mq.pageTableEntryCount = ptes;
  ga->mq.cmdQueueOffset = ptSize; ga->mq.statQueueOffset = ptSize + cmdQ;
  ga->bDmemStack = 1;

  gQ = calloc(1, msgqGetMetaSize());
  if (msgqInit(&gQ, gQ) || msgqTxCreate(gQ, q.va + ptSize, cmdQ, 4096, 4, 12, MSGQ_FLAGS_SWAP_RX)) {
    printf("msgqTxCreate failed\n"); return 1;
  }

  // ---- async init RPCs queued before boot (kgspQueueAsyncInitRpcs)
  uint32_t id = cfg(0), sub = cfg(0x2c), rev = cfg(0x08) & 0xff;
  GspSystemInfo si; memset(&si, 0, sizeof(si));
  si.gpuPhysAddr = 0xed000000ULL;       // BAR0 (assigned-addresses)
  si.gpuPhysFbAddr = 0x4000000000ULL;   // BAR1
  si.gpuPhysInstAddr = 0x4010000000ULL; // BAR3
  si.nvDomainBusDeviceFunc = 4 << 8;    // 0000:04:00.0
  si.maxUserVa = 0x7ffffffff000ULL;
  si.pciConfigMirrorBase = 0x88000; si.pciConfigMirrorSize = 0x1000;
  si.PCIDeviceID = id; si.PCISubDeviceID = sub; si.PCIRevisionID = rev;
  si.oorArch = 1;
  si.bGpuBehindBridge = 1;
  si.hostPageSize = 4096;
  printf("system info: id 0x%08x sub 0x%08x rev 0x%02x, sizeof(GspSystemInfo) %zu\n", id, sub, rev, sizeof(si));
  uint32_t reg[2] = {8, 0};  // empty PACKED_REGISTRY_TABLE {size, numEntries}
  if (sendRpc(FN_GSP_SET_SYSTEM_INFO, &si, sizeof(si)) || sendRpc(FN_SET_REGISTRY, reg, sizeof(reg))) {
    printf("queueing init RPCs failed\n"); return 1;
  }
  if (dry) { printf("dry run: everything allocated and laid out; not touching the falcons\n"); return 0; }

  // ---- kgspBootstrap_TU102 (FWSEC already done by NVBoot)
  printf("resetting GSP into RISC-V, mailbox = libos args 0x%llx\n", gLibosArgs.pa[0]);
  if (falconReset(GSP, GSP_ENGINE)) return 1;
  wr(GSP + F_MAILBOX0, (uint32_t)gLibosArgs.pa[0]); wr(GSP + F_MAILBOX1, (uint32_t)(gLibosArgs.pa[0] >> 32));

  // Booter Load on SEC2 (kgspExecuteBooterLoad_TU102 -> s_prepareHsFalconDirect)
  uint32_t hs = u32(booter, 12), bdata = u32(booter, 16);
  uint32_t sigOff = u32(booter, hs + 0), sigLen = u32(booter, hs + 4), patchLoc = u32(booter, u32(booter, hs + 8));
  uint32_t numSig = u32(booter, u32(booter, hs + 24)), lh = u32(booter, hs + 28);
  uint32_t osCodeOff = u32(booter, lh), osCodeSize = u32(booter, lh + 4), osDataOff = u32(booter, lh + 8),
           osDataSize = u32(booter, lh + 12), appCodeOff = u32(booter, lh + 20), appCodeSize = u32(booter, lh + 24);
  if (numSig != 1 || u32(booter, lh + 16) != 1) { printf("unexpected booter: %u sigs, %u apps\n", numSig, u32(booter, lh + 16)); return 1; }
  uint8_t *bimg = malloc(bootLen); memcpy(bimg, booter + bdata, bootLen - bdata);
  memcpy(bimg + patchLoc, booter + sigOff, sigLen);
  printf("booter: ns code 0x%x+0x%x, sec code 0x%x+0x%x, data 0x%x+0x%x, sig@0x%x (%u bytes)\n", osCodeOff, osCodeSize,
         appCodeOff, appCodeSize, osDataOff, osDataSize, patchLoc, sigLen);
  if (falconReset(SEC2, SEC2_ENGINE)) return 1;
  disableCtxReq(SEC2, SEC2_FBIF);
  imemCopy(SEC2, 0, bimg + osCodeOff, osCodeSize, 0, osCodeOff);
  imemCopy(SEC2, (uint32_t)alignUp(osCodeSize, 256), bimg + appCodeOff, appCodeSize, 1, appCodeOff);
  dmemCopy(SEC2, 0, bimg + osDataOff, osDataSize);
  wr(SEC2 + F_BOOTVEC, 0);
  wr(SEC2 + F_MAILBOX0, (uint32_t)meta.pa[0]); wr(SEC2 + F_MAILBOX1, (uint32_t)(meta.pa[0] >> 32));
  printf("starting Booter Load on SEC2 (WprMeta 0x%llx)\n", meta.pa[0]);
  falconStart(SEC2);
  if (falconWaitHalt(SEC2, 10.0)) { dumpState("booter did not halt"); return 1; }
  uint32_t bm0 = rd(SEC2 + F_MAILBOX0);
  printf("booter halted, mailbox0 0x%x mailbox1 0x%x\n", bm0, rd(SEC2 + F_MAILBOX1));
  if (bm0 != 0) { dumpState("booter error"); return 1; }

  wr(GSP + F_OS, appVersion);
  usleep(1000);
  if (!riscvActive()) { dumpState("RISC-V not active after booter"); return 1; }
  printf("GSP RISC-V core running; linking status queue\n");

  double t0 = now();
  while (msgqRxLink(gQ, q.va + ptSize + cmdQ, statQ, 4096) != 0) {
    if (now() - t0 > 4.0) { dumpState("status queue never initialised"); printf("  LOGINIT put %llu\n", ((uint64_t *)logs[0].va)[0]); return 1; }
    usleep(1000);
  }
  printf("status queue linked after %.0f ms; waiting for GSP_INIT_DONE\n", (now() - t0) * 1000);

  if (waitRpc(EV_GSP_INIT_DONE, 30.0) == 0) {
    printf("GSP_INIT_DONE, rpc_result 0x%x -> %s\n", replyHdr()->rpc_result, replyHdr()->rpc_result == 0 ? "GSP-RM IS UP" : "init failed");
    FILE *sf = fopen(kStateFile, "w");
    if (sf) {
      fprintf(sf, "boottime %llu queue %llu pt %u cmd %u stat %u\nlibos %llu logs %llu %llu %llu %llu\n",
              (unsigned long long)bootTime(), q.id, ptSize, cmdQ, statQ, gLibosArgs.id, logs[0].id, logs[1].id,
              logs[2].id, logs[3].id);
      fclose(sf);
    }
  }
  for (int i = 0; i < 4; i++) printf("  %s put %llu\n", logIds[i], ((uint64_t *)logs[i].va)[0]);
  dumpState("end");
  // DMA buffers stay allocated in NVBoot on purpose: GSP-RM keeps using them.
  return 0;
}

