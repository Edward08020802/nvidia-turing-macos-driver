// nvgpud: the long-lived GPU service for the P15's Quadro T2000. One root process owns GSP-RM: it boots it if this
// power cycle has not (gspBoot), attaches, makes sure the golden GR context exists, and keeps one RM client with our
// own page tables, a compute channel (TURING_COMPUTE_A) and a copy-engine channel alive. Apps talk to it through
// libnvc over the Unix socket NVG_SOCKET (protocol: tools/nvgpud/nvgpud_proto.h).
//
// Work is queued: every LAUNCH / COPY gets the next fence (sequence number) and starts with a host semaphore acquire
// on the previous submission's fence word, so all GPU work runs in one global order across the compute and copy
// channels. The compute QMD and the copy engine release the sequence number into their channel's fence word when done.
// Host-visible buffers live in a pool of NVBoot DMA memory; nvgpud maps them into the client process as well
// (task_for_pid + mach_vm_remap; works for unsigned / non-hardened clients), so clients fill and read them directly.
//
// Limits: all clients share one GPU VA space (no isolation between them); work runs strictly in order (no overlap);
// a channel error (RC/Xid) or 30 s without progress marks the service faulted until it is restarted.
//
// Usage (as root): nvgpud [--pool MiB]   default host pool 64 MiB; stop with SIGINT/SIGTERM.
// The repository root is found from the executable's path (build/nvgpud/nvgpud). While nvgpud runs, nvgsp cannot
// attach (build/nvgsp/gsp.lock).

#include "../nvgsp/gsp_core.c"
#include "nvgpud_proto.h"
#include <errno.h>
#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach/mach_traps.h>
#include <mach/mach_vm.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>

// ---------------------------------------------------------------- range allocator (VRAM, host pool)
typedef struct { uint64_t off, size; } Extent;
typedef struct { Extent *e; uint32_t n, cap; uint64_t total, free, gran; } RangeAlloc;

static void raInit(RangeAlloc *r, uint64_t base, uint64_t size, uint64_t gran) {
  r->cap = 64; r->e = calloc(r->cap, sizeof(Extent)); r->n = 1;
  r->e[0] = (Extent){base, size};
  r->total = r->free = size; r->gran = gran;
}
static void raInsert(RangeAlloc *r, uint32_t at, Extent x) {
  if (r->n == r->cap) { r->cap *= 2; r->e = realloc(r->e, r->cap * sizeof(Extent)); }
  memmove(&r->e[at + 1], &r->e[at], (r->n - at) * sizeof(Extent));
  r->e[at] = x; r->n++;
}
static void raRemove(RangeAlloc *r, uint32_t at) {
  memmove(&r->e[at], &r->e[at + 1], (r->n - at - 1) * sizeof(Extent));
  r->n--;
}
// First fit. size is rounded up to the granularity; align must be a power of two.
static int raAlloc(RangeAlloc *r, uint64_t size, uint64_t align, uint64_t *off) {
  size = alignUp64(size, r->gran);
  if (align < r->gran) align = r->gran;
  for (uint32_t i = 0; i < r->n; i++) {
    Extent x = r->e[i];
    uint64_t a = alignUp64(x.off, align);
    if (a + size > x.off + x.size) continue;
    raRemove(r, i);
    uint32_t at = i;
    if (a > x.off) raInsert(r, at++, (Extent){x.off, a - x.off});
    if (a + size < x.off + x.size) raInsert(r, at, (Extent){a + size, x.off + x.size - a - size});
    r->free -= size;
    *off = a;
    return 0;
  }
  return -1;
}
static void raFree(RangeAlloc *r, uint64_t off, uint64_t size) {
  size = alignUp64(size, r->gran);
  uint32_t i = 0;
  while (i < r->n && r->e[i].off < off) i++;
  raInsert(r, i, (Extent){off, size});
  r->free += size;
  if (i + 1 < r->n && r->e[i].off + r->e[i].size == r->e[i + 1].off) { r->e[i].size += r->e[i + 1].size; raRemove(r, i + 1); }
  if (i > 0 && r->e[i - 1].off + r->e[i - 1].size == r->e[i].off) { r->e[i - 1].size += r->e[i].size; raRemove(r, i); }
}

// ---------------------------------------------------------------- GPU state
#define VRAM_VA_BASE 0x200000000ULL   // VRAM buffers are mapped at VRAM_VA_BASE + physical address (PD1[16..23])
#define STAGE_BYTES (4u << 20)        // sysmem staging buffer for WRITE/READ of VRAM through the copy engine
#define PROGRESS_TIMEOUT 30.0         // seconds without any completed work while work is pending -> faulted
#define COPY_CHUNK (1u << 30)         // largest single copy-engine transfer per submission

enum { CH_GR, CH_CE, NCH };
static GpuCtx gCtx;
static GpuChan gGrCh, gCeCh;
static GpuChan *const gCh[NCH] = {&gGrCh, &gCeCh};
static uint64_t gTlsVa;
static Buf *gPool;                    // host-visible pool: buffers, module code, constant buffers, QMDs, fences
static uint64_t gPoolVa;
static RangeAlloc gPoolRA, gVramRA;
static Buf *gStage;
static uint64_t gStageVa;
static int gFaulted;

static void *poolCpu(uint64_t off) { return gPool->va + off; }

// ---------------------------------------------------------------- fences and ordered submission
static volatile uint32_t *gFence[NCH];  // per-channel fence word: last sequence number that channel completed
static uint64_t gFenceVa[NCH];
static uint32_t gSeq;                    // last submitted sequence number (0 = nothing yet)
static uint32_t gChLast[NCH];            // last sequence number submitted on each channel
static int gLastCh = -1;                 // channel of the last submission
static double gProgressT;
static uint32_t gProgressSeen, gRcSeen;

static int circGe(uint32_t a, uint32_t b) { return (int32_t)(a - b) >= 0; }
// Work is globally ordered, so the later of the two channels' fence words is the overall completed sequence number.
static uint32_t completedSeq(void) {
  uint32_t g = *gFence[CH_GR], c = *gFence[CH_CE];
  return circGe(g, c) ? g : c;
}
static int seqDone(uint32_t s) { return circGe(completedSeq(), s); }
static uint32_t seqNext(void) { return gSeq + 1 ? gSeq + 1 : 1; }

static void fault(const char *why) {
  if (gFaulted) return;
  gFaulted = 1;
  printf("nvgpud: FAULTED (%s): GPU work is refused until nvgpud is restarted (submitted %u, completed %u)\n", why, gSeq,
         completedSeq());
}

// GSP-RM events (NOCAT, RC, ...); an RC on one of our channels means GSP-RM has stopped it.
static void serveEvents(void) {
  int ev;
  while ((ev = recvRpc()) != 0) if (ev > 0) handleEvent();
  if (gRcCount != gRcSeen) {
    gRcSeen = gRcCount;
    printf("nvgpud: RC on chid %u (Xid %u)\n", gRcChid, gRcXid);
    if (gRcChid == gGrCh.chid || gRcChid == gCeCh.chid) fault("channel error");
  }
}

static void watchdog(void) {
  uint32_t c = completedSeq();
  if (c != gProgressSeen || c == gSeq) { gProgressSeen = c; gProgressT = now(); return; }
  if (now() - gProgressT > PROGRESS_TIMEOUT) fault("no progress for 30 s");
}

// Wait until sequence number seq has completed, serving GSP events. NVG_OK, NVG_E_FAULT or NVG_E_TIMEOUT.
static int waitSeq(uint32_t seq, double secs) {
  double t0 = now();
  for (;;) {
    if (seqDone(seq)) return NVG_OK;
    serveEvents();
    watchdog();
    if (gFaulted) return NVG_E_FAULT;
    if (now() - t0 > secs) return NVG_E_TIMEOUT;
    usleep(20);
  }
}

// Pushbuffer space for one submission on ch; when the ring wraps, wait until ch has completed all of its work first
// (the GPU may still be reading older pushbuffer segments until then).
static uint32_t *subBegin(int ch) {
  GpuChan *c = gCh[ch];
  if (gFaulted) return NULL;
  if (c->pbOff + 0x1000 > c->ring.size && waitSeq(gChLast[ch], PROGRESS_TIMEOUT + 1)) return NULL;
  return pbBegin(c);
}
// Start a submission: wait (on the GPU) for the previous submission, whichever channel it went to.
static uint32_t subAcquirePrev(uint32_t *pb) {
  return gLastCh < 0 ? 0 : hostAcquireGeq(pb, gFenceVa[gLastCh], gSeq);
}
static void subCommit(int ch, uint32_t n, uint32_t seq) {
  if (seqDone(gSeq)) gProgressT = now();  // the GPU was idle: progress is measured from now
  chanSubmit(gCh[ch], n);
  gSeq = seq; gChLast[ch] = seq; gLastCh = ch;
}

// Queue a copy-engine transfer of len bytes; the copy engine releases seq into the copy channel's fence word.
static int submitCopy(uint64_t srcVa, uint64_t dstVa, uint32_t len, uint32_t seq) {
  uint32_t *pb = subBegin(CH_CE);
  if (!pb) return NVG_E_FAULT;
  uint32_t n = subAcquirePrev(pb);
  n += ceCopy(pb + n, srcVa, dstVa, len, gFenceVa[CH_CE], seq);
  subCommit(CH_CE, n, seq);
  return NVG_OK;
}
// Queue a compute launch whose QMD releases seq into the compute channel's fence word.
static int submitLaunch(uint64_t qmdVa, uint32_t seq) {
  uint32_t *pb = subBegin(CH_GR);
  if (!pb) return NVG_E_FAULT;
  uint32_t n = subAcquirePrev(pb);
  n += grEmitLaunch(pb + n, gTlsVa, qmdVa);
  subCommit(CH_GR, n, seq);
  return NVG_OK;
}
// Copy through the copy engine and wait for it (WRITE/READ of VRAM via the staging buffer).
static int copySync(uint64_t srcVa, uint64_t dstVa, uint32_t len) {
  uint32_t seq = seqNext();
  int st = submitCopy(srcVa, dstVa, len, seq);
  return st ? st : waitSeq(seq, PROGRESS_TIMEOUT + 1);
}

static int gpuSetup(uint64_t poolBytes) {
  gPtPool = 2048;  // 2048 page tables x 2 MiB = 4 GiB of 4 KiB mappings (all of VRAM + the pool)
  if (ctxCreate(&gCtx)) return -1;
  if (chanCreate(&gCtx, &gGrCh, 0xcafe0020, 17, NV2080_ENGINE_TYPE_GRAPHICS, 0) || grPromote(&gCtx, &gGrCh, 0)) return -1;
  if (rmAlloc(gCtx.hClient, gGrCh.hChan, 0xcafe00c0, TURING_COMPUTE_A, NULL, 0)) return -1;
  uint64_t tlsPa;
  gTlsVa = mapVram(&gCtx, 0x100000, &tlsPa);  // shader local memory (unused by the kernels so far)
  if (chanCreateCe(&gCtx, &gCeCh, 0xcafe0001, 8, NV2080_ENGINE_TYPE_COPY2)) return -1;
  gPool = ctxBuf(&gCtx, "pool", poolBytes, 0);
  gPoolVa = mapBufVa(&gCtx, gPool);
  raInit(&gPoolRA, 0, gPool->size, 256);
  gStage = ctxBuf(&gCtx, "staging", STAGE_BYTES, 0);
  gStageVa = mapBufVa(&gCtx, gStage);
  uint64_t off;
  if (raAlloc(&gPoolRA, 256, 256, &off)) return -1;
  for (int ch = 0; ch < NCH; ch++) {  // fence words 16 bytes apart; start at 0 = "sequence 0 completed"
    gFence[ch] = poolCpu(off + 16 * ch); gFenceVa[ch] = gPoolVa + off + 16 * ch;
    *gFence[ch] = 0;
  }
  uint64_t vbase = alignUp64(gVramNext, 0x10000);
  raInit(&gVramRA, vbase, VRAM_LIMIT - vbase, 0x10000);
  printf("nvgpud: compute chid %u, copy chid %u, host pool %llu MiB at VA 0x%llx, VRAM 0x%llx-0x%llx (%llu MiB) at VA "
         "0x%llx + pa\n", gGrCh.chid, gCeCh.chid, gPool->size >> 20, gPoolVa, vbase, VRAM_LIMIT, (VRAM_LIMIT - vbase) >> 20,
         VRAM_VA_BASE);
  return 0;
}

// ---------------------------------------------------------------- objects owned by connections
enum { MAX_BUFS = 4096, MAX_MODS = 1024, MAX_CLIENTS = 32 };
typedef struct {
  uint32_t owner, mem;      // owner = connection id (0: free slot or zombie)
  uint32_t zombie, releaseSeq;  // freed: release the memory once releaseSeq has completed
  uint64_t off, size, va;   // off = pool offset (host) or VRAM pa
  uint64_t cpu;             // host buffers: address of the mapping in the client process (0 = none)
} DBuf;
typedef struct { uint32_t owner, zombie, releaseSeq; uint64_t off, size, va; } DMod;
typedef struct { uint32_t seq; uint64_t off, size; } Pending;  // pool memory used by queued work (cb0 + QMD)
static DBuf gBufs[MAX_BUFS];         // handle = index; 0 is never used
static DMod gMods[MAX_MODS];
static Pending *gPend;
static uint32_t gPendN, gPendCap, gZombies;

typedef struct {
  int fd; uint32_t id; pid_t pid; mach_port_t task;  // task: the client's task port (MACH_PORT_NULL: no shared memory)
  int waiting; uint32_t waitFence, waitReq; double waitDeadline;  // a parked WAIT
} Client;
static Client gClients[MAX_CLIENTS];
static uint32_t gNextClient = 1;

static void pendAdd(uint32_t seq, uint64_t off, uint64_t size) {
  if (gPendN == gPendCap) { gPendCap = gPendCap ? 2 * gPendCap : 256; gPend = realloc(gPend, gPendCap * sizeof(Pending)); }
  gPend[gPendN++] = (Pending){seq, off, size};
}

// Release pool scratch and freed objects whose work has completed.
static void reap(void) {
  uint32_t c = completedSeq(), k = 0;
  for (uint32_t i = 0; i < gPendN; i++) {
    if (circGe(c, gPend[i].seq)) raFree(&gPoolRA, gPend[i].off, gPend[i].size);
    else gPend[k++] = gPend[i];
  }
  gPendN = k;
  if (!gZombies) return;
  for (uint32_t i = 1; i < MAX_BUFS; i++) {
    DBuf *b = &gBufs[i];
    if (!b->zombie || !circGe(c, b->releaseSeq)) continue;
    if (b->mem == NVG_MEM_VRAM) { ptUnmap(&gCtx, b->va, b->size >> 12); raFree(&gVramRA, b->off, b->size); }
    else raFree(&gPoolRA, b->off, b->size);
    memset(b, 0, sizeof(*b));
    gZombies--;
  }
  for (uint32_t i = 1; i < MAX_MODS; i++) {
    DMod *m = &gMods[i];
    if (!m->zombie || !circGe(c, m->releaseSeq)) continue;
    raFree(&gPoolRA, m->off, m->size);
    memset(m, 0, sizeof(*m));
    gZombies--;
  }
}

// Free = invisible to the client now (and unmapped from it); memory released by reap() once earlier work is done.
static void bufFree(Client *cl, DBuf *b) {
  if (b->cpu && cl && cl->task) mach_vm_deallocate(cl->task, b->cpu, b->size);
  b->cpu = 0; b->owner = 0; b->zombie = 1; b->releaseSeq = gSeq;
  gZombies++;
}
static void modFree(DMod *m) {
  m->owner = 0; m->zombie = 1; m->releaseSeq = gSeq;
  gZombies++;
}
static DBuf *bufGet(Client *cl, uint32_t h) {
  return (h > 0 && h < MAX_BUFS && gBufs[h].owner == cl->id) ? &gBufs[h] : NULL;
}
static DMod *modGet(Client *cl, uint32_t h) {
  return (h > 0 && h < MAX_MODS && gMods[h].owner == cl->id) ? &gMods[h] : NULL;
}

// Map pool pages [off, off + size) into the client (same physical pages: CPU and GPU see the same memory).
static uint64_t mapIntoClient(Client *cl, uint64_t off, uint64_t size) {
  if (!cl->task) return 0;
  mach_vm_address_t addr = 0;
  vm_prot_t cur, max;
  kern_return_t kr = mach_vm_remap(cl->task, &addr, size, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                                   (mach_vm_address_t)(uintptr_t)poolCpu(off), FALSE, &cur, &max, VM_INHERIT_NONE);
  if (kr == KERN_SUCCESS) return addr;
  // Fallback: a named memory entry for the same pages, mapped into the client.
  memory_object_size_t esz = size;
  mach_port_t entry = MACH_PORT_NULL;
  kern_return_t kr2 = mach_make_memory_entry_64(mach_task_self(), &esz, (memory_object_offset_t)(uintptr_t)poolCpu(off),
                                                VM_PROT_READ | VM_PROT_WRITE, &entry, MACH_PORT_NULL);
  if (kr2 == KERN_SUCCESS) {
    addr = 0;
    kr2 = mach_vm_map(cl->task, &addr, size, 0, VM_FLAGS_ANYWHERE, entry, 0, FALSE, VM_PROT_READ | VM_PROT_WRITE,
                      VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
    mach_port_deallocate(mach_task_self(), entry);
    if (kr2 == KERN_SUCCESS) return addr;
  }
  printf("nvgpud: client %u: cannot map host memory into it (remap 0x%x, memory entry 0x%x)\n", cl->id, kr, kr2);
  return 0;
}

// ---------------------------------------------------------------- socket I/O
static int ioRead(int fd, void *p, size_t n) {
  uint8_t *b = p;
  while (n) {
    ssize_t k = read(fd, b, n);
    if (k < 0 && errno == EINTR) continue;
    if (k <= 0) return -1;
    b += k; n -= (size_t)k;
  }
  return 0;
}
static int ioWrite(int fd, const void *p, size_t n) {
  const uint8_t *b = p;
  while (n) {
    ssize_t k = write(fd, b, n);
    if (k < 0 && errno == EINTR) continue;
    if (k <= 0) return -1;
    b += k; n -= (size_t)k;
  }
  return 0;
}
static int ioDrain(int fd, uint64_t n) {
  uint8_t tmp[65536];
  while (n) {
    size_t k = n > sizeof(tmp) ? sizeof(tmp) : (size_t)n;
    if (ioRead(fd, tmp, k)) return -1;
    n -= k;
  }
  return 0;
}
static int reply(Client *cl, uint32_t seq, int32_t status, const void *data, uint32_t len) {
  NvgRep r = {NVG_MAGIC, status, status < 0 ? 0 : len, seq};
  if (ioWrite(cl->fd, &r, sizeof(r))) return -1;
  return (status >= 0 && len) ? ioWrite(cl->fd, data, len) : 0;
}

// ---------------------------------------------------------------- requests
static int opInfo(Client *cl, const NvgReq *q) {
  if (q->len) return -1;
  reap();
  NvgInfo i; memset(&i, 0, sizeof(i));
  snprintf(i.name, sizeof(i.name), "%s", (const char *)gSci.gpuNameString);
  i.vramTotal = gVramRA.total; i.vramFree = gVramRA.free;
  i.hostTotal = gPoolRA.total; i.hostFree = gPoolRA.free;
  i.protocol = NVG_PROTOCOL; i.faulted = (uint32_t)gFaulted;
  i.submitted = gSeq; i.completed = completedSeq();
  i.sharedMemory = cl->task != MACH_PORT_NULL;
  return reply(cl, q->seq, NVG_OK, &i, sizeof(i));
}

static int opAlloc(Client *cl, const NvgReq *q) {
  NvgAllocReq a;
  if (q->len != sizeof(a) || ioRead(cl->fd, &a, sizeof(a))) return -1;
  if (!a.size || a.size > (4ULL << 30) || a.mem > NVG_MEM_VRAM) return reply(cl, q->seq, NVG_E_ARG, NULL, 0);
  uint32_t h = 1;
  while (h < MAX_BUFS && (gBufs[h].owner || gBufs[h].zombie)) h++;
  if (h == MAX_BUFS) return reply(cl, q->seq, NVG_E_NOMEM, NULL, 0);
  DBuf *b = &gBufs[h];
  int vram = a.mem == NVG_MEM_VRAM;
  RangeAlloc *ra = vram ? &gVramRA : &gPoolRA;
  uint64_t gran = vram ? 0x10000 : 0x1000, size = alignUp64(a.size, gran), off;  // host: whole pages (mappable)
  if (raAlloc(ra, size, gran, &off)) {
    reap();
    if (raAlloc(ra, size, gran, &off)) return reply(cl, q->seq, NVG_E_NOMEM, NULL, 0);
  }
  if (vram) {
    *b = (DBuf){cl->id, NVG_MEM_VRAM, 0, 0, off, size, VRAM_VA_BASE + off, 0};
    ptMapVramRange(&gCtx, b->va, off, size >> 12, 0);
  } else {
    memset(poolCpu(off), 0, size);
    *b = (DBuf){cl->id, NVG_MEM_HOST, 0, 0, off, size, gPoolVa + off, 0};
    b->cpu = mapIntoClient(cl, off, size);
  }
  NvgAllocRep r = {h, 0, b->va, b->size, b->cpu};
  return reply(cl, q->seq, NVG_OK, &r, sizeof(r));
}

static int opFree(Client *cl, const NvgReq *q, int module) {
  NvgHandle hd;
  if (q->len != sizeof(hd) || ioRead(cl->fd, &hd, sizeof(hd))) return -1;
  if (module) {
    DMod *m = modGet(cl, hd.handle);
    if (!m) return reply(cl, q->seq, NVG_E_HANDLE, NULL, 0);
    modFree(m);
  } else {
    DBuf *b = bufGet(cl, hd.handle);
    if (!b) return reply(cl, q->seq, NVG_E_HANDLE, NULL, 0);
    bufFree(cl, b);
  }
  reap();
  return reply(cl, q->seq, NVG_OK, NULL, 0);
}

static int opWrite(Client *cl, const NvgReq *q) {
  NvgWriteReq w;
  if (q->len < sizeof(w) || ioRead(cl->fd, &w, sizeof(w))) return -1;
  uint64_t n = q->len - sizeof(w);
  DBuf *b = bufGet(cl, w.handle);
  int st = !b ? NVG_E_HANDLE : (w.offset > b->size || n > b->size - w.offset) ? NVG_E_ARG : NVG_OK;
  if (st) return ioDrain(cl->fd, n) ? -1 : reply(cl, q->seq, st, NULL, 0);
  if (b->mem == NVG_MEM_HOST) {
    waitSeq(gSeq, PROGRESS_TIMEOUT + 1);  // ordered after earlier GPU work (a fault does not stop host writes)
    if (ioRead(cl->fd, poolCpu(b->off + w.offset), n)) return -1;
  } else {
    for (uint64_t done = 0; done < n;) {
      uint32_t k = (uint32_t)((n - done) > STAGE_BYTES ? STAGE_BYTES : (n - done));
      if (ioRead(cl->fd, gStage->va, k)) return -1;  // the previous chunk's copy has completed (copySync)
      if (st == NVG_OK) st = copySync(gStageVa, b->va + w.offset + done, k);
      done += k;
    }
  }
  return reply(cl, q->seq, st, NULL, 0);
}

static int opRead(Client *cl, const NvgReq *q) {
  NvgReadReq rq;
  if (q->len != sizeof(rq) || ioRead(cl->fd, &rq, sizeof(rq))) return -1;
  DBuf *b = bufGet(cl, rq.handle);
  int st = !b ? NVG_E_HANDLE
                : (rq.offset > b->size || rq.size > b->size - rq.offset || rq.size > NVG_MAX_PAYLOAD) ? NVG_E_ARG : NVG_OK;
  if (st) return reply(cl, q->seq, st, NULL, 0);
  if (b->mem == NVG_MEM_HOST) {
    st = waitSeq(gSeq, PROGRESS_TIMEOUT + 1);  // earlier GPU work may still write this buffer
    if (st) return reply(cl, q->seq, st, NULL, 0);
    return reply(cl, q->seq, NVG_OK, poolCpu(b->off + rq.offset), (uint32_t)rq.size);
  }
  // VRAM: the first chunk is copied before the reply header so a copy error can still be reported as a status.
  uint32_t k = (uint32_t)(rq.size > STAGE_BYTES ? STAGE_BYTES : rq.size);
  if (k && (st = copySync(b->va + rq.offset, gStageVa, k))) return reply(cl, q->seq, st, NULL, 0);
  NvgRep r = {NVG_MAGIC, NVG_OK, (uint32_t)rq.size, q->seq};
  if (ioWrite(cl->fd, &r, sizeof(r))) return -1;
  for (uint64_t done = 0; done < rq.size;) {
    if (done && copySync(b->va + rq.offset + done, gStageVa, k)) return -1;  // mid-stream error: drop the connection
    if (ioWrite(cl->fd, gStage->va, k)) return -1;
    done += k;
    k = (uint32_t)((rq.size - done) > STAGE_BYTES ? STAGE_BYTES : (rq.size - done));
  }
  return 0;
}

static int opModuleLoad(Client *cl, const NvgReq *q) {
  uint64_t n = q->len;
  uint32_t h = 1;
  while (h < MAX_MODS && (gMods[h].owner || gMods[h].zombie)) h++;
  uint64_t off, size = alignUp64(n, 256) + 256;  // + room for the instruction prefetcher past the end
  int st = (!n || n % 16 || n > (1u << 20)) ? NVG_E_ARG : h == MAX_MODS ? NVG_E_NOMEM : NVG_OK;
  if (st == NVG_OK && raAlloc(&gPoolRA, size, 256, &off)) { reap(); if (raAlloc(&gPoolRA, size, 256, &off)) st = NVG_E_NOMEM; }
  if (st) return ioDrain(cl->fd, n) ? -1 : reply(cl, q->seq, st, NULL, 0);
  memset(poolCpu(off), 0, size);
  if (ioRead(cl->fd, poolCpu(off), n)) { raFree(&gPoolRA, off, size); return -1; }
  gMods[h] = (DMod){cl->id, 0, 0, off, size, gPoolVa + off};
  NvgHandle r = {h, 0};
  return reply(cl, q->seq, NVG_OK, &r, sizeof(r));
}

static int opLaunch(Client *cl, const NvgReq *q) {
  NvgLaunchReq l;
  uint8_t params[NVG_MAX_PARAMS];
  if (q->len < sizeof(l) || ioRead(cl->fd, &l, sizeof(l))) return -1;
  uint64_t n = q->len - sizeof(l);
  if (n != l.paramBytes || n > NVG_MAX_PARAMS) return ioDrain(cl->fd, n) ? -1 : reply(cl, q->seq, NVG_E_ARG, NULL, 0);
  if (n && ioRead(cl->fd, params, n)) return -1;
  DMod *m = modGet(cl, l.module);
  if (!m) return reply(cl, q->seq, NVG_E_HANDLE, NULL, 0);
  uint64_t threads = (uint64_t)l.block[0] * l.block[1] * l.block[2];
  if (!threads || threads > 1024 || l.block[2] > 64 || !l.grid[0] || !l.grid[1] || !l.grid[2] || l.grid[1] > 65535 ||
      l.grid[2] > 65535 || l.grid[0] > 0x7fffffff || l.smem > 0xc000 || !l.regs || l.regs > 255 ||
      threads * l.regs > 65536 || l.barriers > 16)
    return reply(cl, q->seq, NVG_E_ARG, NULL, 0);
  if (gFaulted) return reply(cl, q->seq, NVG_E_FAULT, NULL, 0);

  // Constant buffer 0 (0x400) and the QMD (0x100) live in the pool until this launch has completed.
  uint64_t off;
  if (raAlloc(&gPoolRA, 0x500, 256, &off)) { reap(); if (raAlloc(&gPoolRA, 0x500, 256, &off)) return reply(cl, q->seq, NVG_E_NOMEM, NULL, 0); }
  uint32_t *cb0 = poolCpu(off), *qmd = poolCpu(off + 0x400);
  memset(cb0, 0, 0x500);
  for (int i = 0; i < 3; i++) { cb0[i] = l.block[i]; cb0[3 + i] = l.grid[i]; }
  cb0[0x28 / 4] = 0x00fffff0;
  memcpy((uint8_t *)cb0 + 0x160, params, n);
  GrKernel k = {"client", NULL, 0, {l.grid[0], l.grid[1], l.grid[2]}, {l.block[0], l.block[1], l.block[2]}, l.smem, l.regs,
                l.barriers, NULL, 0};
  uint32_t seq = seqNext();
  qmdBuildEx(qmd, m->va, gPoolVa + off, 0x400, &k, gFenceVa[CH_GR], seq);
  __sync_synchronize();
  int st = submitLaunch(gPoolVa + off + 0x400, seq);
  if (st) { raFree(&gPoolRA, off, 0x500); return reply(cl, q->seq, st, NULL, 0); }
  pendAdd(seq, off, 0x500);
  NvgFenceRep r = {seq, 0};
  return reply(cl, q->seq, NVG_OK, &r, sizeof(r));
}

static int opCopy(Client *cl, const NvgReq *q) {
  NvgCopyReq c;
  if (q->len != sizeof(c) || ioRead(cl->fd, &c, sizeof(c))) return -1;
  DBuf *d = bufGet(cl, c.dst), *s = bufGet(cl, c.src);
  if (!d || !s) return reply(cl, q->seq, NVG_E_HANDLE, NULL, 0);
  if (!c.size || c.dstOffset > d->size || c.size > d->size - c.dstOffset || c.srcOffset > s->size ||
      c.size > s->size - c.srcOffset ||
      (d == s && c.dstOffset < c.srcOffset + c.size && c.srcOffset < c.dstOffset + c.size))  // overlapping
    return reply(cl, q->seq, NVG_E_ARG, NULL, 0);
  for (uint64_t done = 0; done < c.size;) {
    uint32_t k = (uint32_t)((c.size - done) > COPY_CHUNK ? COPY_CHUNK : (c.size - done));
    int st = submitCopy(s->va + c.srcOffset + done, d->va + c.dstOffset + done, k, seqNext());
    if (st) return reply(cl, q->seq, st, NULL, 0);
    done += k;
  }
  NvgFenceRep r = {gSeq, 0};
  return reply(cl, q->seq, NVG_OK, &r, sizeof(r));
}

// WAIT: answered at once if the fence has completed (after a short spin), otherwise parked until it completes, the
// service faults or the timeout passes (the main loop finishes it).
static int opWait(Client *cl, const NvgReq *q) {
  NvgWaitReq w;
  if (q->len != sizeof(w) || ioRead(cl->fd, &w, sizeof(w))) return -1;
  if (w.fence && circGe(w.fence, seqNext())) return reply(cl, q->seq, NVG_E_ARG, NULL, 0);  // not submitted yet
  int st = waitSeq(w.fence, w.timeoutMs < 2 ? w.timeoutMs / 1000.0 : 0.002);
  if (st != NVG_E_TIMEOUT || w.timeoutMs < 2) return reply(cl, q->seq, st, NULL, 0);
  cl->waiting = 1; cl->waitFence = w.fence; cl->waitReq = q->seq; cl->waitDeadline = now() + w.timeoutMs / 1000.0;
  return 0;
}

// Serve one request. Returns -1 when the connection must be closed (EOF, I/O or protocol error).
static int serveOne(Client *cl) {
  NvgReq q;
  if (ioRead(cl->fd, &q, sizeof(q))) return -1;
  if (q.magic != NVG_MAGIC || q.len > NVG_MAX_PAYLOAD + 4096) { printf("nvgpud: client %u: bad request header\n", cl->id); return -1; }
  switch (q.op) {
    case NVG_OP_INFO: return opInfo(cl, &q);
    case NVG_OP_ALLOC: return opAlloc(cl, &q);
    case NVG_OP_FREE: return opFree(cl, &q, 0);
    case NVG_OP_WRITE: return opWrite(cl, &q);
    case NVG_OP_READ: return opRead(cl, &q);
    case NVG_OP_MODULE_LOAD: return opModuleLoad(cl, &q);
    case NVG_OP_MODULE_FREE: return opFree(cl, &q, 1);
    case NVG_OP_LAUNCH: return opLaunch(cl, &q);
    case NVG_OP_COPY: return opCopy(cl, &q);
    case NVG_OP_WAIT: return opWait(cl, &q);
    default: return ioDrain(cl->fd, q.len) ? -1 : reply(cl, q.seq, NVG_E_PROTO, NULL, 0);
  }
}

static void dropClient(Client *cl) {
  uint32_t nb = 0, nm = 0;
  for (uint32_t i = 1; i < MAX_BUFS; i++) if (gBufs[i].owner == cl->id) { bufFree(cl, &gBufs[i]); nb++; }
  for (uint32_t i = 1; i < MAX_MODS; i++) if (gMods[i].owner == cl->id) { modFree(&gMods[i]); nm++; }
  reap();
  printf("nvgpud: client %u (pid %d) disconnected (freed %u buffers, %u modules)\n", cl->id, cl->pid, nb, nm);
  if (cl->task) mach_port_deallocate(mach_task_self(), cl->task);
  close(cl->fd);
  memset(cl, 0, sizeof(*cl));
  cl->fd = -1;
}

// Finish parked WAITs whose fence completed, whose timeout passed, or that can no longer complete (fault).
static void serviceWaits(void) {
  for (int i = 0; i < MAX_CLIENTS; i++) {
    Client *cl = &gClients[i];
    if (cl->fd < 0 || !cl->waiting) continue;
    int st = seqDone(cl->waitFence) ? NVG_OK : gFaulted ? NVG_E_FAULT : now() > cl->waitDeadline ? NVG_E_TIMEOUT : 1;
    if (st == 1) continue;
    cl->waiting = 0;
    if (reply(cl, cl->waitReq, st, NULL, 0)) dropClient(cl);
  }
}

// ---------------------------------------------------------------- main
static volatile sig_atomic_t gQuit;
static void onSignal(int sig) { (void)sig; gQuit = 1; }

// The repository root, from this executable's path (<root>/build/nvgpud/nvgpud).
static int chdirRoot(void) {
  char path[PATH_MAX], real[PATH_MAX];
  uint32_t len = sizeof(path);
  if (_NSGetExecutablePath(path, &len) || !realpath(path, real)) return -1;
  char *d = dirname(dirname(dirname(real)));
  return chdir(d);
}

// Is GSP-RM up from an nvgsp/nvgpud boot of this power cycle? (state file from this boot + RISC-V running)
static int gspUpThisBoot(void) {
  FILE *f = fopen(kStateFile, "r");
  if (!f) return 0;
  unsigned long long bt = 0;
  int n = fscanf(f, "boottime %llu", &bt);
  fclose(f);
  return n == 1 && bt == bootTime() && riscvActive();
}

static void acceptClient(int ls) {
  int fd = accept(ls, NULL, NULL);
  if (fd < 0) return;
  int slot = -1;
  for (int i = 0; i < MAX_CLIENTS; i++) if (gClients[i].fd < 0) { slot = i; break; }
  if (slot < 0) { printf("nvgpud: too many clients\n"); close(fd); return; }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  Client *cl = &gClients[slot];
  memset(cl, 0, sizeof(*cl));
  cl->fd = fd; cl->id = gNextClient++;
  socklen_t len = sizeof(cl->pid);
  kern_return_t kr = KERN_FAILURE;
  if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &cl->pid, &len) == 0) kr = task_for_pid(mach_task_self(), cl->pid, &cl->task);
  if (kr != KERN_SUCCESS) cl->task = MACH_PORT_NULL;
  printf("nvgpud: client %u connected (pid %d, shared memory %s)\n", cl->id, cl->pid,
         cl->task ? "yes" : "no: task_for_pid failed, data goes through WRITE/READ");
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  uint64_t poolMiB = 64;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--pool") && i + 1 < argc) poolMiB = strtoull(argv[++i], NULL, 0);
    else { fprintf(stderr, "usage: nvgpud [--pool MiB]\n"); return 1; }
  }
  if (poolMiB < 8 || poolMiB > 256) { fprintf(stderr, "--pool: 8..256 MiB\n"); return 1; }
  if (chdirRoot()) { fprintf(stderr, "cannot find the repository root from the executable path\n"); return 1; }
  signal(SIGPIPE, SIG_IGN);
  struct sigaction sa; memset(&sa, 0, sizeof(sa)); sa.sa_handler = onSignal;  // no SA_RESTART: poll() returns EINTR
  sigaction(SIGINT, &sa, NULL); sigaction(SIGTERM, &sa, NULL);

  if (gspOpen()) return 1;
  if (!gspUpThisBoot()) {
    printf("nvgpud: GSP-RM is not up this power cycle: booting it\n");
    if (gspBoot(0)) return 1;
  }
  if (gspAttach() || gspInit() || grFetchInfo()) return 1;
  if (!gGoldenDone && grGolden()) return 1;
  if (gpuSetup(poolMiB << 20)) { printf("nvgpud: GPU setup failed\n"); ctxDestroy(&gCtx); return 1; }

  int ls = socket(AF_UNIX, SOCK_STREAM, 0);
  struct sockaddr_un sun; memset(&sun, 0, sizeof(sun));
  sun.sun_family = AF_UNIX;
  snprintf(sun.sun_path, sizeof(sun.sun_path), "%s", NVG_SOCKET);
  unlink(NVG_SOCKET);  // a stale socket from an earlier run (the GSP lock already excludes a second nvgpud)
  if (ls < 0 || bind(ls, (struct sockaddr *)&sun, sizeof(sun)) || listen(ls, 8)) {
    printf("nvgpud: cannot listen on %s: %s\n", NVG_SOCKET, strerror(errno));
    ctxDestroy(&gCtx);
    return 1;
  }
  chown(NVG_SOCKET, 0, 20);  // root:staff, 0660: local users in group staff may use the GPU
  chmod(NVG_SOCKET, 0660);
  for (int i = 0; i < MAX_CLIENTS; i++) gClients[i].fd = -1;
  printf("nvgpud: ready on %s ('%s', %llu MiB VRAM free, %llu MiB host pool free, protocol %d)\n", NVG_SOCKET,
         (const char *)gSci.gpuNameString, gVramRA.free >> 20, gPoolRA.free >> 20, NVG_PROTOCOL);

  while (!gQuit) {
    struct pollfd pfd[1 + MAX_CLIENTS];
    int idx[1 + MAX_CLIENTS], n = 0, busy = completedSeq() != gSeq;
    pfd[n] = (struct pollfd){ls, POLLIN, 0}; idx[n++] = -1;
    for (int i = 0; i < MAX_CLIENTS; i++) {
      if (gClients[i].fd < 0) continue;
      busy |= gClients[i].waiting;
      // A client with a parked WAIT gets no new request served (only hang-up is watched) until it is answered.
      pfd[n] = (struct pollfd){gClients[i].fd, (short)(gClients[i].waiting ? 0 : POLLIN), 0}; idx[n++] = i;
    }
    int r = poll(pfd, (nfds_t)n, busy ? 1 : 10);
    serveEvents();
    watchdog();
    reap();
    serviceWaits();
    if (r <= 0) continue;
    if (pfd[0].revents & POLLIN) acceptClient(ls);
    for (int j = 1; j < n; j++) {
      Client *cl = &gClients[idx[j]];
      if (cl->fd != pfd[j].fd) continue;  // dropped meanwhile
      if (pfd[j].revents & (POLLHUP | POLLERR)) { if (!(pfd[j].revents & POLLIN)) { dropClient(cl); continue; } }
      if ((pfd[j].revents & POLLIN) && !cl->waiting && serveOne(cl) < 0) dropClient(cl);
    }
  }

  printf("nvgpud: shutting down\n");
  for (int i = 0; i < MAX_CLIENTS; i++) if (gClients[i].fd >= 0) dropClient(&gClients[i]);
  close(ls);
  unlink(NVG_SOCKET);
  if (!gFaulted && waitSeq(gSeq, 5.0)) printf("nvgpud: queued work did not finish\n");
  ctxDestroy(&gCtx);  // frees the RM client (channels, VA space) and then our DMA buffers
  return 0;
}
