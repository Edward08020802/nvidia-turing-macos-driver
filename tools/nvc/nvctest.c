// nvctest: end-to-end test of nvgpud + libnvc, run as a normal user, with the kernels from kernels/*.s
// (build/nvgsp/kernels.h). Covers host buffers shared with this process, an async copy -> kernel -> copy pipeline
// across the copy and compute channels with one wait, 1000 queued launches, freeing a buffer while work using it is
// queued, nvcWrite/nvcRead through the staging path, wait timeouts and error paths, and that every buffer is returned.
// nvctest --leak: allocate and exit without freeing (nvgpud releases a closed connection's objects).
#include "nvc.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "kernels.h"

static int gFails;
#define CHECK(call) do { int st_ = (call); if (st_) { printf("FAIL %s: %s (%d)\n", #call, nvcError(st_), st_); exit(1); } } while (0)
#define CHECKPTR(p) do { if (!(p)) { printf("FAIL %s: host buffer not mapped into this process\n", #p); exit(1); } } while (0)

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
static void result(const char *what, uint64_t bad, uint64_t total) {
  printf("   %-56s %llu/%llu correct -> %s\n", what, total - bad, total, bad ? "FAIL" : "OK");
  if (bad) gFails++;
}

int main(int argc, char **argv) {
  NvcDevice *d;
  CHECK(nvcOpen(&d));
  if (argc > 1 && !strcmp(argv[1], "--leak")) {
    NvcBuf b, h; NvcModule m; NvcFence f;
    void *cpu;
    CHECK(nvcAlloc(d, 256u << 20, NVC_MEM_VRAM, &b, NULL, NULL));
    CHECK(nvcAlloc(d, 1u << 20, NVC_MEM_HOST, &h, NULL, &cpu));
    CHECK(nvcModuleLoad(d, kKernelGid, sizeof(kKernelGid), &m));
    CHECK(nvcCopy(d, b, 0, h, 0, 1u << 20, &f));  // still queued or running when the connection closes
    printf("--leak: 256 MiB VRAM + 1 MiB host + 1 module + a queued copy; exiting without freeing or waiting\n");
    return 0;
  }
  NvcInfo info, after;
  CHECK(nvcInfo(d, &info));
  printf("device '%s': VRAM %llu/%llu MiB free, host pool %llu/%llu MiB free, shared memory %s%s\n", info.name,
         info.vramFree >> 20, info.vramTotal >> 20, info.hostFree >> 20, info.hostTotal >> 20,
         info.sharedMemory ? "yes" : "NO", info.faulted ? " (FAULTED)" : "");
  if (!info.sharedMemory) { printf("nvctest needs shared host buffers (nvgpud could not get this task)\n"); return 1; }

  NvcModule mGid, mSmem, mAtom, mSaxpy;
  CHECK(nvcModuleLoad(d, kKernelGid, sizeof(kKernelGid), &mGid));
  CHECK(nvcModuleLoad(d, kKernelSmemRev, sizeof(kKernelSmemRev), &mSmem));
  CHECK(nvcModuleLoad(d, kKernelAtomics, sizeof(kKernelAtomics), &mAtom));
  CHECK(nvcModuleLoad(d, kKernelSaxpy, sizeof(kKernelSaxpy), &mSaxpy));
  double ms;

  {  // 1. host buffer used through its pointer: CPU fills, kernel writes, CPU reads (no data through the socket)
    const uint32_t N = 65536, n = 65000;
    NvcBuf b; uint64_t va; uint32_t *h;
    CHECK(nvcAlloc(d, (N + 64) * 4, NVC_MEM_HOST, &b, &va, (void **)&h)); CHECKPTR(h);
    for (uint32_t i = 0; i < N + 64; i++) h[i] = 0xdeadbeef;
    struct { uint64_t out; uint32_t n; } p = {va, n};
    NvcLaunch L = {{64, 1, 1}, {1024, 1, 1}, 0, 16, 0};
    CHECK(nvcLaunch(d, mGid, &L, &p, sizeof(p), &ms));
    uint64_t bad = 0;
    for (uint32_t i = 0; i < N + 64; i++) bad += h[i] != (i < n ? i : 0xdeadbeef);
    printf("-> gid 64x1024 into a shared host buffer at %p: launch + wait %.2f ms\n", (void *)h, ms);
    result("out[i] = i for i < 65000, rest untouched (read by pointer)", bad, N + 64);
    CHECK(nvcFree(d, b));
  }
  {  // 2. async pipeline: host x,y -> VRAM (copy engine), saxpy on VRAM (compute), VRAM y -> host (copy); one wait
    const uint32_t n = 4u << 20, T = 256;
    const uint64_t bytes = (uint64_t)n * 4;
    const float a = 1.75f;
    NvcBuf hx, hy, hr, vx, vy; uint64_t gx, gy; float *x, *y, *res;
    CHECK(nvcAlloc(d, bytes, NVC_MEM_HOST, &hx, NULL, (void **)&x)); CHECKPTR(x);
    CHECK(nvcAlloc(d, bytes, NVC_MEM_HOST, &hy, NULL, (void **)&y)); CHECKPTR(y);
    CHECK(nvcAlloc(d, bytes, NVC_MEM_HOST, &hr, NULL, (void **)&res)); CHECKPTR(res);
    CHECK(nvcAlloc(d, bytes, NVC_MEM_VRAM, &vx, &gx, NULL));
    CHECK(nvcAlloc(d, bytes, NVC_MEM_VRAM, &vy, &gy, NULL));
    float *want = malloc(bytes);
    for (uint32_t i = 0; i < n; i++) {
      x[i] = (float)(i % 1000) * 0.25f - 31.0f;
      y[i] = (float)(i / 1000) * 0.5f + 0.125f;
      want[i] = fmaf(a, x[i], y[i]);
    }
    NvcFence f1, f2, f3, f4;
    double t0 = now();
    CHECK(nvcCopy(d, vx, 0, hx, 0, bytes, &f1));
    CHECK(nvcCopy(d, vy, 0, hy, 0, bytes, &f2));
    struct { uint64_t x, y; float a; uint32_t n; } p = {gx, gy, a, n};
    NvcLaunch L = {{n / T, 1, 1}, {T, 1, 1}, 0, 16, 0};
    CHECK(nvcLaunchAsync(d, mSaxpy, &L, &p, sizeof(p), &f3));
    CHECK(nvcCopy(d, hr, 0, vy, 0, bytes, &f4));
    double tq = now() - t0;
    CHECK(nvcWait(d, f4, NVC_WAIT_FOREVER));
    double tt = now() - t0;
    uint64_t bad = 0;
    for (uint32_t i = 0; i < n; i++) bad += memcmp(&res[i], &want[i], 4) != 0;
    printf("-> pipeline copy, copy, saxpy, copy (fences %u %u %u %u): queued in %.2f ms, done after %.2f ms\n", f1, f2,
           f3, f4, tq * 1000, tt * 1000);
    result("result = fmaf(1.75, x, y) after one wait, bit-exact", bad, n);
    CHECK(nvcLaunch(d, mSaxpy, &L, &p, sizeof(p), &ms));  // the kernel alone (y changes again; not checked)
    printf("   saxpy kernel alone: %.2f ms launch + wait = %.1f GB/s of VRAM traffic (12 bytes per element)\n", ms,
           n * 12.0 / (ms * 1e6));
    // copy-engine bandwidth on its own: 16 MiB host -> VRAM and back
    t0 = now();
    CHECK(nvcCopy(d, vx, 0, hx, 0, bytes, &f1));
    CHECK(nvcWait(d, f1, NVC_WAIT_FOREVER));
    double up = now() - t0;
    t0 = now();
    CHECK(nvcCopy(d, hr, 0, vx, 0, bytes, &f1));
    CHECK(nvcWait(d, f1, NVC_WAIT_FOREVER));
    double down = now() - t0;
    bad = memcmp(res, x, bytes) != 0;
    printf("   copy engine: host -> VRAM %.0f MB/s, VRAM -> host %.0f MB/s (16 MiB each, incl. IPC)\n",
           bytes / up / 1e6, bytes / down / 1e6);
    result("x -> VRAM -> host round trip identical", bad, 1);
    free(want);
    CHECK(nvcFree(d, hx)); CHECK(nvcFree(d, hy)); CHECK(nvcFree(d, hr)); CHECK(nvcFree(d, vx)); CHECK(nvcFree(d, vy));
  }
  {  // 3. 1000 launches queued back to back, one wait (pushbuffer wraps several times)
    const uint32_t LAUNCHES = 1000, T = 256;
    NvcBuf bc, bt; uint64_t vc, vt;
    CHECK(nvcAlloc(d, 16, NVC_MEM_VRAM, &bc, &vc, NULL));
    CHECK(nvcAlloc(d, T * 4, NVC_MEM_VRAM, &bt, &vt, NULL));
    uint32_t zero[4] = {0, 0, 0, 0};
    CHECK(nvcWrite(d, bc, 0, zero, sizeof(zero)));
    struct { uint64_t cnt, tickets; } p = {vc, vt};
    NvcLaunch L = {{1, 1, 1}, {T, 1, 1}, 0, 16, 0};
    NvcFence f = 0;
    double t0 = now();
    for (uint32_t i = 0; i < LAUNCHES; i++) CHECK(nvcLaunchAsync(d, mAtom, &L, &p, sizeof(p), &f));
    double tq = now() - t0;
    CHECK(nvcWait(d, f, NVC_WAIT_FOREVER));
    double tt = now() - t0;
    uint32_t c[4];
    CHECK(nvcRead(d, bc, 0, c, sizeof(c)));
    uint32_t want0 = LAUNCHES * T, want1 = LAUNCHES * (T * (T - 1) / 2);
    printf("-> %u queued launches: submitted in %.1f ms, all done after %.1f ms (%.0f launches/s); counters %u %u %u\n",
           LAUNCHES, tq * 1000, tt * 1000, LAUNCHES / tt, c[0], c[1], c[2]);
    result("counters = 256000, 32640000, 256000", c[0] != want0 || c[1] != want1 || c[2] != want0, 1);
    // 4. free while queued work still uses the buffers: 200 more launches, free counters and tickets at once, wait
    for (uint32_t i = 0; i < 200; i++) CHECK(nvcLaunchAsync(d, mAtom, &L, &p, sizeof(p), &f));
    CHECK(nvcFree(d, bc));
    CHECK(nvcFree(d, bt));
    CHECK(nvcWait(d, f, NVC_WAIT_FOREVER));
    CHECK(nvcInfo(d, &after));
    printf("-> freed a buffer with 200 launches still queued on it: wait OK, faulted %d\n", after.faulted);
    result("deferred free: no fault", after.faulted != 0, 1);
  }
  {  // 5. VRAM through nvcWrite/nvcRead (staging path) + shared memory and barrier
    const uint32_t CT = 32, T = 512, N = CT * T;
    NvcBuf b; uint64_t va;
    CHECK(nvcAlloc(d, N * 4, NVC_MEM_VRAM, &b, &va, NULL));
    uint32_t *h = malloc(N * 4);
    for (uint32_t i = 0; i < N; i++) h[i] = 0xdeadbeef;
    CHECK(nvcWrite(d, b, 0, h, N * 4));
    struct { uint64_t out; } p = {va};
    NvcLaunch L = {{CT, 1, 1}, {T, 1, 1}, T * 4, 16, 1};
    NvcFence f;
    CHECK(nvcLaunchAsync(d, mSmem, &L, &p, sizeof(p), &f));
    CHECK(nvcRead(d, b, 0, h, N * 4));  // ordered after the launch without an explicit wait
    uint64_t bad = 0;
    for (uint32_t i = 0; i < N; i++) bad += h[i] != ((i / T) << 16 | (T - 1 - i % T));
    printf("-> smem_rev 32x512 on VRAM, read back with nvcRead right after the async launch\n");
    result("out[gid] = cta << 16 | smem[511 - tid]", bad, N);
    free(h);
    CHECK(nvcFree(d, b));
  }
  {  // 6. waits and error paths
    NvcBuf b, vb; uint64_t va, vva;
    CHECK(nvcAlloc(d, 4096, NVC_MEM_HOST, &b, &va, NULL));
    CHECK(nvcAlloc(d, 64u << 20, NVC_MEM_VRAM, &vb, &vva, NULL));
    NvcFence f;
    CHECK(nvcCopy(d, vb, 0, vb, 32u << 20, 32u << 20, &f));  // 32 MiB VRAM -> VRAM, then poll it with timeout 0
    int busy = nvcWait(d, f, 0);
    int done = nvcWait(d, f, NVC_WAIT_FOREVER);
    NvcLaunch big = {{1, 1, 1}, {2048, 1, 1}, 0, 16, 0};
    int e1 = nvcLaunchAsync(d, mGid, &big, NULL, 0, NULL);
    int e2 = nvcLaunchAsync(d, 999, &big, NULL, 0, NULL);
    uint32_t w = 0;
    int e3 = nvcWrite(d, b, 4096, &w, 4);
    int e4 = nvcFree(d, 4000);
    int e5 = nvcWait(d, f + 1000, 10);
    int e6 = nvcCopy(d, vb, 0, vb, 1024, 4096, NULL);  // overlapping
    int ok = (busy == NVC_OK || busy == NVC_E_TIMEOUT) && done == NVC_OK && e1 == NVC_E_ARG && e2 == NVC_E_HANDLE &&
             e3 == NVC_E_ARG && e4 == NVC_E_HANDLE && e5 == NVC_E_ARG && e6 == NVC_E_ARG;
    printf("-> wait(timeout 0) on a running copy -> %d, then wait -> %d; block 2048 -> %d, bad module -> %d, write past "
           "end -> %d, bad buffer -> %d, future fence -> %d, overlapping copy -> %d: %s\n", busy, done, e1, e2, e3, e4, e5,
           e6, ok ? "OK" : "FAIL");
    if (!ok) gFails++;
    CHECK(nvcFree(d, b));
    CHECK(nvcFree(d, vb));
  }
  CHECK(nvcModuleFree(d, mGid));
  CHECK(nvcModuleFree(d, mSmem));
  CHECK(nvcModuleFree(d, mAtom));
  CHECK(nvcModuleFree(d, mSaxpy));
  CHECK(nvcSync(d));
  CHECK(nvcInfo(d, &after));
  int leak = after.vramFree != info.vramFree || after.hostFree != info.hostFree;
  printf("-> after freeing everything: VRAM free %llu MiB, host pool free %llu MiB, fences %u/%u: %s\n",
         after.vramFree >> 20, after.hostFree >> 20, after.completed, after.submitted, leak ? "LEAK" : "all returned");
  if (leak || after.faulted) gFails++;
  nvcClose(d);
  printf("nvctest: %s\n", gFails ? "FAILURES" : "ALL OK");
  return gFails ? 1 : 0;
}
