// libnvc: client side of the nvgpud protocol (tools/nvgpud/nvgpud_proto.h). One blocking request at a time per
// NvcDevice; not thread-safe (use one NvcDevice per thread).
#include "nvc.h"
#include "../nvgpud/nvgpud_proto.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

struct NvcDevice { int fd; uint32_t seq; NvcFence last; };  // last: newest fence this connection got

#define CHUNK (32u << 20)  // per WRITE/READ request (below NVG_MAX_PAYLOAD)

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

// One request: header + fixed part + data; reply: header, then exactly rLen bytes into rFixed and rData.
static int call(NvcDevice *d, uint32_t op, const void *fixed, uint32_t fixedLen, const void *data, uint64_t dataLen,
                void *rFixed, uint32_t rFixedLen, void *rData, uint64_t rDataLen) {
  if (!d || d->fd < 0) return NVC_E_IO;
  NvgReq q = {NVG_MAGIC, op, (uint32_t)(fixedLen + dataLen), ++d->seq};
  if (ioWrite(d->fd, &q, sizeof(q)) || (fixedLen && ioWrite(d->fd, fixed, fixedLen)) ||
      (dataLen && ioWrite(d->fd, data, dataLen)))
    goto broken;
  NvgRep r;
  if (ioRead(d->fd, &r, sizeof(r)) || r.magic != NVG_MAGIC || r.seq != q.seq) goto broken;
  if (r.status < 0) return r.status;
  if (r.len != rFixedLen + rDataLen) goto broken;
  if ((rFixedLen && ioRead(d->fd, rFixed, rFixedLen)) || (rDataLen && ioRead(d->fd, rData, rDataLen))) goto broken;
  return NVC_OK;
broken:
  close(d->fd);
  d->fd = -1;
  return NVC_E_IO;
}

int nvcOpen(NvcDevice **dev) {
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  struct sockaddr_un sun; memset(&sun, 0, sizeof(sun));
  sun.sun_family = AF_UNIX;
  strncpy(sun.sun_path, NVG_SOCKET, sizeof(sun.sun_path) - 1);
  if (fd < 0 || connect(fd, (struct sockaddr *)&sun, sizeof(sun))) { if (fd >= 0) close(fd); return NVC_E_CONNECT; }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  NvcDevice *d = calloc(1, sizeof(*d));
  d->fd = fd;
  *dev = d;
  return NVC_OK;
}

void nvcClose(NvcDevice *dev) {
  if (!dev) return;
  if (dev->fd >= 0) close(dev->fd);  // nvgpud releases this connection's buffers and modules
  free(dev);
}

int nvcInfo(NvcDevice *dev, NvcInfo *info) {
  NvgInfo i;
  int st = call(dev, NVG_OP_INFO, NULL, 0, NULL, 0, &i, sizeof(i), NULL, 0);
  if (st) return st;
  memset(info, 0, sizeof(*info));
  memcpy(info->name, i.name, sizeof(info->name));
  info->name[sizeof(info->name) - 1] = 0;
  info->vramTotal = i.vramTotal; info->vramFree = i.vramFree;
  info->hostTotal = i.hostTotal; info->hostFree = i.hostFree;
  info->faulted = (int)i.faulted;
  info->sharedMemory = (int)i.sharedMemory;
  info->submitted = i.submitted; info->completed = i.completed;
  return NVC_OK;
}

int nvcAlloc(NvcDevice *dev, uint64_t size, int mem, NvcBuf *buf, uint64_t *gpuVa, void **cpu) {
  NvgAllocReq a = {size, (uint32_t)mem, 0};
  NvgAllocRep r;
  int st = call(dev, NVG_OP_ALLOC, &a, sizeof(a), NULL, 0, &r, sizeof(r), NULL, 0);
  if (st) return st;
  *buf = r.handle;
  if (gpuVa) *gpuVa = r.gpuVa;
  if (cpu) *cpu = (void *)(uintptr_t)r.cpuAddr;
  return NVC_OK;
}

int nvcFree(NvcDevice *dev, NvcBuf buf) {
  NvgHandle h = {buf, 0};
  return call(dev, NVG_OP_FREE, &h, sizeof(h), NULL, 0, NULL, 0, NULL, 0);
}

int nvcWrite(NvcDevice *dev, NvcBuf buf, uint64_t offset, const void *data, uint64_t size) {
  for (uint64_t done = 0; done < size; ) {
    uint64_t k = size - done > CHUNK ? CHUNK : size - done;
    NvgWriteReq w = {buf, 0, offset + done};
    int st = call(dev, NVG_OP_WRITE, &w, sizeof(w), (const uint8_t *)data + done, k, NULL, 0, NULL, 0);
    if (st) return st;
    done += k;
  }
  return NVC_OK;
}

int nvcRead(NvcDevice *dev, NvcBuf buf, uint64_t offset, void *data, uint64_t size) {
  for (uint64_t done = 0; done < size; ) {
    uint64_t k = size - done > CHUNK ? CHUNK : size - done;
    NvgReadReq rq = {buf, 0, offset + done, k};
    int st = call(dev, NVG_OP_READ, &rq, sizeof(rq), NULL, 0, NULL, 0, (uint8_t *)data + done, k);
    if (st) return st;
    done += k;
  }
  return NVC_OK;
}

int nvcModuleLoad(NvcDevice *dev, const void *code, uint64_t size, NvcModule *module) {
  NvgHandle r;
  int st = call(dev, NVG_OP_MODULE_LOAD, NULL, 0, code, size, &r, sizeof(r), NULL, 0);
  if (st) return st;
  *module = r.handle;
  return NVC_OK;
}

int nvcModuleFree(NvcDevice *dev, NvcModule module) {
  NvgHandle h = {module, 0};
  return call(dev, NVG_OP_MODULE_FREE, &h, sizeof(h), NULL, 0, NULL, 0, NULL, 0);
}

int nvcLaunchAsync(NvcDevice *dev, NvcModule module, const NvcLaunch *cfg, const void *params, uint32_t paramBytes,
                   NvcFence *fence) {
  NvgLaunchReq l; memset(&l, 0, sizeof(l));
  l.module = module;
  for (int i = 0; i < 3; i++) {
    l.grid[i] = cfg->grid[i] ? cfg->grid[i] : 1;
    l.block[i] = cfg->block[i] ? cfg->block[i] : 1;
  }
  l.smem = cfg->smem; l.regs = cfg->regs ? cfg->regs : 32; l.barriers = cfg->barriers; l.paramBytes = paramBytes;
  NvgFenceRep r;
  int st = call(dev, NVG_OP_LAUNCH, &l, sizeof(l), params, paramBytes, &r, sizeof(r), NULL, 0);
  if (st) return st;
  dev->last = r.fence;
  if (fence) *fence = r.fence;
  return NVC_OK;
}

int nvcCopy(NvcDevice *dev, NvcBuf dst, uint64_t dstOffset, NvcBuf src, uint64_t srcOffset, uint64_t size,
            NvcFence *fence) {
  NvgCopyReq c = {dst, src, dstOffset, srcOffset, size};
  NvgFenceRep r;
  int st = call(dev, NVG_OP_COPY, &c, sizeof(c), NULL, 0, &r, sizeof(r), NULL, 0);
  if (st) return st;
  dev->last = r.fence;
  if (fence) *fence = r.fence;
  return NVC_OK;
}

int nvcWait(NvcDevice *dev, NvcFence fence, uint32_t timeoutMs) {
  NvgWaitReq w = {fence, timeoutMs};
  return call(dev, NVG_OP_WAIT, &w, sizeof(w), NULL, 0, NULL, 0, NULL, 0);
}

int nvcSync(NvcDevice *dev) { return nvcWait(dev, dev->last, NVC_WAIT_FOREVER); }

static double nowSecs(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }

int nvcLaunch(NvcDevice *dev, NvcModule module, const NvcLaunch *cfg, const void *params, uint32_t paramBytes,
              double *ms) {
  double t0 = nowSecs();
  NvcFence f;
  int st = nvcLaunchAsync(dev, module, cfg, params, paramBytes, &f);
  if (!st) st = nvcWait(dev, f, NVC_WAIT_FOREVER);
  if (!st && ms) *ms = (nowSecs() - t0) * 1000;
  return st;
}

const char *nvcError(int status) {
  switch (status) {
    case NVC_OK: return "ok";
    case NVC_E_PROTO: return "malformed request";
    case NVC_E_ARG: return "invalid argument";
    case NVC_E_NOMEM: return "out of memory or handles";
    case NVC_E_HANDLE: return "unknown handle";
    case NVC_E_TIMEOUT: return "not completed within the timeout";
    case NVC_E_FAULT: return "GPU channel faulted (restart nvgpud)";
    case NVC_E_CONNECT: return "cannot connect to nvgpud (" NVG_SOCKET ")";
    case NVC_E_IO: return "connection to nvgpud lost";
    default: return "unknown error";
  }
}
