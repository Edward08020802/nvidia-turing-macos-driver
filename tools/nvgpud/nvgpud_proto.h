// nvgpud wire protocol: a Unix stream socket (NVG_SOCKET). Every request is an NvgReq followed by `len` payload
// bytes, every reply an NvgRep followed by `len` payload bytes, one reply per request, in order. Little-endian,
// natural alignment. Shared by tools/nvgpud/nvgpud.c (the daemon) and tools/nvc (libnvc, the client library).
//
// Ordering (protocol 2): GPU work (LAUNCH, COPY, and the copies behind WRITE/READ of VRAM) runs in one global order
// across all connections; each submission waits on the GPU for the one before it. LAUNCH and COPY return a fence
// (sequence number); WAIT(fence) returns when that work and everything submitted before it has completed. WRITE and
// READ are synchronous and ordered after all earlier work. FREE is deferred on the daemon side until the work
// submitted before it has completed. Host buffers are also mapped into the client process (cpuAddr) when the daemon
// can obtain the client's task port; otherwise cpuAddr is 0 and WRITE/READ move the data.
#pragma once
#include <stdint.h>

#define NVG_SOCKET "/var/run/nvgpud.sock"
#define NVG_MAGIC 0x3147564eu            // "NVG1"
#define NVG_PROTOCOL 2
#define NVG_MAX_PAYLOAD (64u << 20)      // per request / reply; libnvc splits larger reads and writes
#define NVG_MAX_PARAMS 0x2a0             // kernel parameter bytes (constant bank 0 from 0x160 to 0x400)

enum NvgOp {
  NVG_OP_INFO = 1,      // -> NvgInfo
  NVG_OP_ALLOC,         // NvgAllocReq -> NvgAllocRep
  NVG_OP_FREE,          // NvgHandle
  NVG_OP_WRITE,         // NvgWriteReq + data
  NVG_OP_READ,          // NvgReadReq -> data
  NVG_OP_MODULE_LOAD,   // sm_75 code (16-byte instructions, e.g. tools/sass.py -o) -> NvgHandle
  NVG_OP_MODULE_FREE,   // NvgHandle
  NVG_OP_LAUNCH,        // NvgLaunchReq + params -> NvgFenceRep (queued; returns at once)
  NVG_OP_COPY,          // NvgCopyReq -> NvgFenceRep (copy engine, buffer to buffer; queued)
  NVG_OP_WAIT,          // NvgWaitReq -> (status only)
};

enum NvgStatus {
  NVG_OK = 0,
  NVG_E_PROTO = -1,     // malformed request
  NVG_E_ARG = -2,       // bad size / offset / launch shape / fence
  NVG_E_NOMEM = -3,     // out of VRAM, host pool or handles
  NVG_E_HANDLE = -4,    // unknown handle or not owned by this connection
  NVG_E_TIMEOUT = -5,   // WAIT: not completed within the timeout (the work is still running)
  NVG_E_FAULT = -6,     // GSP-RM stopped a channel (RC / Xid) or the GPU stopped making progress; restart nvgpud
};

enum NvgMem { NVG_MEM_HOST = 0, NVG_MEM_VRAM = 1 };

typedef struct { uint32_t magic, op, len, seq; } NvgReq;
typedef struct { uint32_t magic; int32_t status; uint32_t len, seq; } NvgRep;

typedef struct {
  char name[64];                          // GET_GSP_STATIC_INFO gpuNameString
  uint64_t vramTotal, vramFree;           // VRAM available to clients
  uint64_t hostTotal, hostFree;           // host-visible (sysmem) pool
  uint32_t protocol, faulted;
  uint32_t submitted, completed;          // fences
  uint32_t sharedMemory, pad;             // 1: host buffers of this connection are mapped into it
} NvgInfo;
typedef struct { uint64_t size; uint32_t mem, pad; } NvgAllocReq;
typedef struct { uint32_t handle, pad; uint64_t gpuVa, size, cpuAddr; } NvgAllocRep;
typedef struct { uint32_t handle, pad; } NvgHandle;
typedef struct { uint32_t handle, pad; uint64_t offset; } NvgWriteReq;
typedef struct { uint32_t handle, pad; uint64_t offset, size; } NvgReadReq;
typedef struct {
  uint32_t module;
  uint32_t grid[3], block[3];
  uint32_t smem;                          // shared memory bytes per CTA
  uint32_t regs;                          // registers per thread (QMD REGISTER_COUNT_V)
  uint32_t barriers;                      // CTA barriers used (BAR.SYNC 0 -> 1)
  uint32_t paramBytes;                    // = request payload after this struct, copied to c[0x0][0x160]
} NvgLaunchReq;
typedef struct { uint32_t dst, src; uint64_t dstOffset, srcOffset, size; } NvgCopyReq;
typedef struct { uint32_t fence, pad; } NvgFenceRep;
typedef struct { uint32_t fence, timeoutMs; } NvgWaitReq;
