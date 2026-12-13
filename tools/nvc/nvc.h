// libnvc: compute on the P15's Quadro T2000 from any (non-root) macOS process, through the nvgpud service.
// Kernels are sm_75 machine code (tools/sass.py output: 16-byte instructions). Parameters are a byte blob that the
// kernel reads from constant bank 0 at 0x160; c[0x0][0x0..0x8] hold the block size, c[0x0][0xc..0x14] the grid size.
//
// GPU work (launches and copies) is queued and runs in submission order; nvcLaunchAsync / nvcCopy return a fence,
// nvcWait(fence) blocks until that work and everything submitted before it is done. Host buffers (NVC_MEM_HOST) are
// mapped into this process (cpu pointer from nvcAlloc) and shared with the GPU: write them before submitting work
// that reads them, read them after waiting for the work that writes them. nvcWrite / nvcRead work for every buffer
// and are ordered after earlier work. All calls return NVC_OK (0) or a negative NVC_E_* code; nvcError() names it.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
  NVC_OK = 0,
  NVC_E_PROTO = -1, NVC_E_ARG = -2, NVC_E_NOMEM = -3, NVC_E_HANDLE = -4,
  NVC_E_TIMEOUT = -5,    // nvcWait: not done within the timeout (still running)
  NVC_E_FAULT = -6,      // the GPU channel faulted; nvgpud refuses work until restarted
  NVC_E_CONNECT = -100,  // nvgpud not running, or no permission on its socket
  NVC_E_IO = -101,       // the connection to nvgpud broke
};
enum { NVC_MEM_HOST = 0, NVC_MEM_VRAM = 1 };  // host-visible sysmem (GPU reads it over PCIe) or GPU memory
#define NVC_WAIT_FOREVER 0xffffffffu

typedef struct NvcDevice NvcDevice;
typedef uint32_t NvcBuf;
typedef uint32_t NvcModule;
typedef uint32_t NvcFence;                     // 0 = no work

typedef struct {
  char name[64];
  uint64_t vramTotal, vramFree, hostTotal, hostFree;
  int faulted;                                 // nonzero: nvgpud refuses GPU work until restarted
  int sharedMemory;                            // nonzero: host buffers are mapped into this process
  uint32_t submitted, completed;               // fences (all connections)
} NvcInfo;

typedef struct {
  uint32_t grid[3];                            // CTAs (0 counts as 1)
  uint32_t block[3];                           // threads per CTA (0 counts as 1), at most 1024
  uint32_t smem;                               // shared memory bytes per CTA
  uint32_t regs;                               // registers per thread; 0 = 32
  uint32_t barriers;                           // CTA barriers the kernel uses (BAR.SYNC 0 -> 1)
} NvcLaunch;

int nvcOpen(NvcDevice **dev);
void nvcClose(NvcDevice *dev);                 // nvgpud frees this connection's buffers and modules
int nvcInfo(NvcDevice *dev, NvcInfo *info);
// cpu (optional): host buffers' address in this process (NULL for VRAM, or if nvgpud could not share the memory).
int nvcAlloc(NvcDevice *dev, uint64_t size, int mem, NvcBuf *buf, uint64_t *gpuVa, void **cpu);
int nvcFree(NvcDevice *dev, NvcBuf buf);       // safe while queued work still uses the buffer
int nvcWrite(NvcDevice *dev, NvcBuf buf, uint64_t offset, const void *data, uint64_t size);
int nvcRead(NvcDevice *dev, NvcBuf buf, uint64_t offset, void *data, uint64_t size);
int nvcModuleLoad(NvcDevice *dev, const void *code, uint64_t size, NvcModule *module);
int nvcModuleFree(NvcDevice *dev, NvcModule module);
int nvcLaunchAsync(NvcDevice *dev, NvcModule module, const NvcLaunch *cfg, const void *params, uint32_t paramBytes,
                   NvcFence *fence);
// Copy engine, buffer to buffer (host <-> VRAM, VRAM <-> VRAM, ...); ranges in one buffer must not overlap.
int nvcCopy(NvcDevice *dev, NvcBuf dst, uint64_t dstOffset, NvcBuf src, uint64_t srcOffset, uint64_t size,
            NvcFence *fence);
int nvcWait(NvcDevice *dev, NvcFence fence, uint32_t timeoutMs);
int nvcSync(NvcDevice *dev);                   // wait for all work this connection has submitted
// nvcLaunchAsync + nvcWait. ms (optional): wall time of the two calls.
int nvcLaunch(NvcDevice *dev, NvcModule module, const NvcLaunch *cfg, const void *params, uint32_t paramBytes,
              double *ms);
const char *nvcError(int status);

#ifdef __cplusplus
}
#endif
