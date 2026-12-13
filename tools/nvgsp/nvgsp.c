// nvgsp: stage 2 of the P15 Quadro T2000 (TU117) bring-up - boot NVIDIA's GSP-RM firmware from userspace.
// Talks to NVBoot.kext's root-only user client (BAR0 read/write, DMA buffers that stay alive in the kext).
// Stage 1 (FWSEC-FRTS, WPR2 up) is done by NVBoot at boot; this tool does the rest of RM's Turing boot:
//   kgspCalculateFbLayout_TU102, kgspCreateRadix3, libos init args, GspMsgQueuesInit, SET_SYSTEM_INFO +
//   SET_REGISTRY queued, GSP reset into RISC-V, Booter Load on SEC2 (direct HS load), FALCON_OS, status queue link,
//   then serve events (RUN_CPU_SEQUENCER) until GSP_INIT_DONE.
// Reference: ref/open-gpu-kernel-modules @570.144 (src/kernel/gpu/gsp/...), notes in gsp-boot.md.
// Usage (run from the repository root, as root):
//   nvgsp [--dry-run]            boot GSP-RM (once per power cycle); --dry-run allocates + lays out only
//   nvgsp --attach <cmd>...      talk to the already-running GSP-RM (state from build/nvgsp/state.txt):
//        events  drain + print pending events      init   SET_GUEST_SYSTEM_INFO + GET_GSP_STATIC_INFO
//        alloc   client/device/subdevice + GPU_GET_NAME_STRING control, then free the client
//        copy    VA space + page tables, CE channel, 16 KiB copy-engine copy + semaphore, then free the client
//        vram    1 MiB sysmem -> VRAM -> sysmem through the CE (two submissions), PRAMIN spot-check
//        compute golden GR context, compute channel + TURING_COMPUTE_A, launch EXIT and out[tid]=tid kernels
//        asm     compute, then two kernels scheduled by tools/sass.py (out[tid]=tid, out[i]=i*i+7 for i<20)
//        suite   kernel suite: 16x1024 grid, shared memory + BAR.SYNC, VRAM atomics, fp32 saxpy (all results checked)
//        grload  compute object + SET_OBJECT pushed (context load only, no launch); grload-rmsize: same, but MAIN
//                promoted with RM's image size (without the 64 subcontext headers) as before 2026-11-08 18:06
//        gr0/gr1 compute with no launch / only the EXIT launch (teardown experiments; all GR commands free the
//                compute object, the channel and the client one by one, timed, with GR/FECS register dumps)
//   nvgsp --dump <buffer id> <file>   save one of NVBoot's DMA buffers (GSP logs, queues)

// Shared code (GSP boot/attach, RPCs, contexts, channels, compute dispatch): gsp_core.c.
#include "gsp_core.c"

static int cmdAlloc(void) {
  // Handles in the same ranges nouveau uses for its RM objects; the client id varies per run.
  uint32_t hClient = 0xc1d00000 | (getpid() & 0xffff), hDevice = 0xde1d0000, hSubdevice = 0x5d1d0000;
  NV0000_ALLOC_PARAMETERS root; memset(&root, 0, sizeof(root));
  root.hClient = hClient; root.processID = getpid();
  strcpy(root.processName, "nvgsp");
  NV0080_ALLOC_PARAMETERS dev; memset(&dev, 0, sizeof(dev));
  dev.deviceId = 0; dev.hClientShare = hClient; dev.vaMode = NV_DEVICE_ALLOCATION_VAMODE_OPTIONAL_MULTIPLE_VASPACES;
  NV2080_ALLOC_PARAMETERS sub = {0};
  printf("-> allocating client 0x%08x, device, subdevice\n", hClient);
  if (rmAlloc(hClient, hClient, hClient, NV01_ROOT, &root, sizeof(root))) return -1;
  int rc = -1;
  if (!rmAlloc(hClient, hClient, hDevice, NV01_DEVICE_0, &dev, sizeof(dev)) &&
      !rmAlloc(hClient, hDevice, hSubdevice, NV20_SUBDEVICE_0, &sub, sizeof(sub))) {
    NV2080_CTRL_GPU_GET_NAME_STRING_PARAMS name; memset(&name, 0, sizeof(name));
    name.gpuNameStringFlags = NV2080_CTRL_GPU_GET_NAME_STRING_FLAGS_TYPE_ASCII;
    if (!rmControl(hClient, hSubdevice, NV2080_CTRL_CMD_GPU_GET_NAME_STRING, &name, sizeof(name))) {
      printf("   GPU_GET_NAME_STRING -> '%s'\n", (char *)name.gpuNameString.ascii);
      rc = 0;
    }
  }
  rmFree(hClient, hClient, hClient);  // freeing the client frees the device + subdevice under it
  return rc;
}

// copy: sysmem -> sysmem CE copy (the first M4 test).
static int cmdCopy(void) {
  GpuCtx c; GpuChan ch;
  int rc = -1;
  uint32_t savedWin = rd(BAR0_WINDOW);
  if (ctxCreate(&c) || chanCreateCe(&c, &ch, 0xcafe0001, 8, NV2080_ENGINE_TYPE_COPY2)) goto out;
  {
    const uint32_t LEN = 0x4000, PAYLOAD = 0x600dc0de;
    Buf data = *ctxBuf(&c, "data", 0xa000, 0);                 // +0 semaphore, +0x2000 src, +0x6000 dst
    uint64_t va = mapBufVa(&c, &data);
    uint32_t *sem = (uint32_t *)data.va, *src = (uint32_t *)(data.va + 0x2000), *dst = (uint32_t *)(data.va + 0x6000);
    for (uint32_t i = 0; i < LEN / 4; i++) { src[i] = 0xa5000000u ^ (i * 2654435761u); dst[i] = 0; }
    uint32_t n = ceCopy(pbBegin(&ch), va + 0x2000, va + 0x6000, LEN, va, PAYLOAD);
    double t0 = now();
    chanSubmit(&ch, n);
    int ok = waitSem(sem, PAYLOAD, 3.0) == 0;
    uint32_t bad = 0;
    for (uint32_t i = 0; i < LEN / 4; i++) if (dst[i] != src[i]) bad++;
    printf("   %.2f ms: semaphore 0x%08x, GP_GET %u, %u/%u words differ -> %s\n", (now() - t0) * 1000, *sem,
           vramRd(ch.userd + 0x88), bad, LEN / 4, (ok && !bad) ? "COPY ENGINE COPY OK" : "FAILED");
    if (ok && !bad) rc = 0;
  }
out:
  wr(BAR0_WINDOW, savedWin); gWin = 0xffffffff;
  ctxDestroy(&c);
  return rc;
}

// vram: sysmem -> VRAM -> sysmem as two separate submissions on one channel; spot-check VRAM through PRAMIN.
static int cmdVram(void) {
  GpuCtx c; GpuChan ch;
  int rc = -1;
  uint32_t savedWin = rd(BAR0_WINDOW);
  if (ctxCreate(&c) || chanCreateCe(&c, &ch, 0xcafe0001, 8, NV2080_ENGINE_TYPE_COPY2)) goto out;
  {
    const uint32_t LEN = 0x100000;                              // 1 MiB
    Buf src = *ctxBuf(&c, "src", LEN, 0), dst = *ctxBuf(&c, "dst", LEN, 0), sem = *ctxBuf(&c, "sem", 0x1000, 0);
    uint64_t srcVa = mapBufVa(&c, &src), dstVa = mapBufVa(&c, &dst), semVa = mapBufVa(&c, &sem), vram;
    uint64_t vramVa = mapVram(&c, LEN, &vram);
    uint32_t *s = (uint32_t *)src.va, *d = (uint32_t *)dst.va;
    volatile uint32_t *sm = (uint32_t *)sem.va;
    for (uint32_t i = 0; i < LEN / 4; i++) { s[i] = 0x5a000000u ^ (i * 2246822519u); d[i] = 0; }
    printf("-> VRAM buffer 0x%llx (1 MiB) at VA 0x%llx\n", vram, vramVa);

    double t0 = now();
    uint32_t n = ceCopy(pbBegin(&ch), srcVa, vramVa, LEN, semVa, 1);
    chanSubmit(&ch, n);
    if (waitSem(sm, 1, 3.0)) { printf("   upload timed out (sem 0x%x, GP_GET %u)\n", *sm, vramRd(ch.userd + 0x88)); goto out; }
    double t1 = now();
    uint32_t probe[4] = {vramRd(vram), vramRd(vram + 4), vramRd(vram + LEN - 8), vramRd(vram + LEN - 4)};
    int probeOk = probe[0] == s[0] && probe[1] == s[1] && probe[2] == s[LEN / 4 - 2] && probe[3] == s[LEN / 4 - 1];
    printf("   upload sysmem->VRAM %.2f ms; PRAMIN spot-check %s (%08x %08x .. %08x %08x)\n", (t1 - t0) * 1000,
           probeOk ? "matches" : "MISMATCH", probe[0], probe[1], probe[2], probe[3]);

    n = ceCopy(pbBegin(&ch), vramVa, dstVa, LEN, semVa, 2);
    chanSubmit(&ch, n);
    if (waitSem(sm, 2, 3.0)) { printf("   download timed out (sem 0x%x, GP_GET %u)\n", *sm, vramRd(ch.userd + 0x88)); goto out; }
    double t2 = now();
    uint32_t bad = 0;
    for (uint32_t i = 0; i < LEN / 4; i++) if (d[i] != s[i]) bad++;
    printf("   download VRAM->sysmem %.2f ms; GP_GET %u; %u/%u words differ -> %s\n", (t2 - t1) * 1000,
           vramRd(ch.userd + 0x88), bad, LEN / 4, (!bad && probeOk) ? "VRAM ROUND TRIP OK" : "FAILED");
    if (!bad && probeOk) rc = 0;
  }
out:
  wr(BAR0_WINDOW, savedWin); gWin = 0xffffffff;
  ctxDestroy(&c);
  return rc;
}

// sm_75 SASS kernels: kernels/*.s assembled by tools/sass.py into build/nvgsp/kernels.h (tools/nvgsp/build.sh).
// 128-bit instructions as lo/hi qwords (lo = opcode/operands, hi = operands + control/scheduling).
// kKernelExit and kKernelStoreTid are bit-identical to the hand-encoded words that ran on 2026-11-08.
#include "kernels.h"

// What out[] must hold after a launch (out = c[0x0][0x160], n = c[0x0][0x168]; untouched words stay 0xdeadbeef).
enum { CHECK_NONE, CHECK_TID, CHECK_IOTA_SQ };
static uint32_t expectOut(int check, uint32_t i, uint32_t n) {
  if (i >= n) return 0xdeadbeef;
  return check == CHECK_TID ? i : i * i + 7;     // CHECK_IOTA_SQ: i * i + 7
}

static int grLaunch(GpuCtx *c, GpuChan *ch, const char *name, const uint64_t *code, size_t codeBytes, uint64_t tlsVa,
                    uint32_t threads, int check, uint32_t nOut) {
  Buf *b = ctxBuf(c, "kernel", 0x4000, 0);       // +0 code, +0x1000 cb0, +0x2000 QMD, +0x3000 sem + out
  uint64_t va = mapBufVa(c, b);
  if (codeBytes > 0x1000) { printf("kernel %s too big (%zu bytes)\n", name, codeBytes); return -1; }
  memset(b->va, 0, b->size);
  memcpy(b->va, code, codeBytes);
  uint32_t *cb0 = (uint32_t *)(b->va + 0x1000);
  volatile uint32_t *sem = (uint32_t *)(b->va + 0x3000), *out = (uint32_t *)(b->va + 0x3100);
  cb0[0x28 / 4] = 0x00fffff0;                     // stack pointer (unused by these kernels)
  uint64_t outVa = va + 0x3100;
  cb0[0x160 / 4] = (uint32_t)outVa; cb0[0x164 / 4] = (uint32_t)(outVa >> 32);
  cb0[0x168 / 4] = nOut;
  for (uint32_t i = 0; i < 64; i++) out[i] = 0xdeadbeef;
  const uint32_t PAYLOAD = 0x0c0ffee0 | (check & 0xf);
  qmdBuild((uint32_t *)(b->va + 0x2000), va, va + 0x1000, 0x200, threads, va + 0x3000, PAYLOAD);
  __sync_synchronize();

  printf("-> launch %s: %u threads, code VA 0x%llx, QMD VA 0x%llx\n", name, threads, va, va + 0x2000);
  double t0 = now();
  if (grSubmitQmd(ch, tlsVa, va + 0x2000)) return -1;
  int ok = waitSem(sem, PAYLOAD, 3.0) == 0;
  printf("   %.2f ms: QMD release 0x%08x (%s), GP_GET %u\n", (now() - t0) * 1000, *sem, ok ? "kernel completed" : "TIMEOUT",
         vramRd(ch->userd + 0x88));
  if (!ok) return -1;
  if (check != CHECK_NONE) {
    uint32_t bad = 0;
    for (uint32_t i = 0; i <= threads; i++) if (out[i] != expectOut(check, i, nOut)) bad++;   // out[threads] untouched
    printf("   out[0..3] = %u %u %u %u, out[n-1] = %u, out[n] = 0x%x, out[%u] = 0x%x; %u/%u wrong -> %s\n", out[0],
           out[1], out[2], out[3], out[nOut - 1], out[nOut], threads, out[threads], bad, threads + 1,
           bad ? "KERNEL OUTPUT WRONG" : "KERNEL OUTPUT OK");
    return bad ? -1 : 0;
  }
  return 0;
}

static int suiteReport(const char *what, uint32_t bad, uint32_t total, uint32_t first, uint32_t got, uint32_t want) {
  if (bad) printf("   %s: %u/%u wrong, first at %u: 0x%08x, expected 0x%08x -> FAIL\n", what, bad, total, first, got, want);
  else printf("   %s: %u/%u correct -> OK\n", what, total, total);
  return bad ? 1 : 0;
}

// suite: multi-CTA grids with 1024-thread blocks, shared memory + BAR.SYNC, global atomics on VRAM, fp32 FFMA.
static int grSuite(GpuCtx *c, GpuChan *ch, uint64_t tlsVa) {
  Arena a;
  arenaInit(c, &a, 4 << 20);
  int fails = 0;
  double ms;

  {  // gid: 16 CTAs x 1024 threads, n = 16000 (the last CTA's tail exits early)
    const uint32_t N = 16384, n = 16000;
    uint64_t outVa;
    uint32_t *out = arenaAlloc(&a, (N + 64) * 4, 256, &outVa);
    for (uint32_t i = 0; i < N + 64; i++) out[i] = 0xdeadbeef;
    struct { uint64_t out; uint32_t n; } p = {outVa, n};
    GrKernel k = {"gid", kKernelGid, sizeof(kKernelGid), {16, 1, 1}, {1024, 1, 1}, 0, 16, 0, &p, sizeof(p)};
    if (grDispatch(ch, &a, tlsVa, &k, &ms)) return -1;
    uint32_t bad = 0, first = 0, got = 0, want = 0;
    for (uint32_t i = 0; i < N + 64; i++) {
      uint32_t w = i < n ? i : 0xdeadbeef;
      if (out[i] != w && !bad++) { first = i; got = out[i]; want = w; }
    }
    fails += suiteReport("out[i] = i for i < 16000, rest untouched", bad, N + 64, first, got, want);
  }
  {  // smem_rev: 16 CTAs x 256 threads, 1 KiB shared memory, one barrier
    const uint32_t CT = 16, T = 256, N = CT * T;
    uint64_t outVa;
    uint32_t *out = arenaAlloc(&a, (N + 64) * 4, 256, &outVa);
    for (uint32_t i = 0; i < N + 64; i++) out[i] = 0xdeadbeef;
    struct { uint64_t out; } p = {outVa};
    GrKernel k = {"smem_rev", kKernelSmemRev, sizeof(kKernelSmemRev), {CT, 1, 1}, {T, 1, 1}, T * 4, 16, 1, &p, sizeof(p)};
    if (grDispatch(ch, &a, tlsVa, &k, &ms)) return -1;
    uint32_t bad = 0, first = 0, got = 0, want = 0;
    for (uint32_t i = 0; i < N + 64; i++) {
      uint32_t w = i < N ? ((i / T) << 16 | (T - 1 - i % T)) : 0xdeadbeef;
      if (out[i] != w && !bad++) { first = i; got = out[i]; want = w; }
    }
    fails += suiteReport("out[gid] = cta << 16 | smem[255 - tid]", bad, N + 64, first, got, want);
  }
  {  // atomics: 16 CTAs x 256 threads; counters in VRAM, tickets in sysmem
    const uint32_t CT = 16, T = 256, N = CT * T;
    uint64_t cntPa, cntVa = mapVram(c, 0x10000, &cntPa), tkVa;
    for (int i = 0; i < 4; i++) vramWr(cntPa + 4 * i, 0);
    uint32_t *tk = arenaAlloc(&a, N * 4, 256, &tkVa);
    for (uint32_t i = 0; i < N; i++) tk[i] = 0xdeadbeef;
    struct { uint64_t cnt, tickets; } p = {cntVa, tkVa};
    GrKernel k = {"atomics (VRAM counters)", kKernelAtomics, sizeof(kKernelAtomics), {CT, 1, 1}, {T, 1, 1}, 0, 16, 0, &p,
                  sizeof(p)};
    if (grDispatch(ch, &a, tlsVa, &k, &ms)) return -1;
    uint32_t c0 = vramRd(cntPa), c1 = vramRd(cntPa + 4), c2 = vramRd(cntPa + 8), w1 = N * (N - 1) / 2;
    printf("   counters: %u (want %u), %u (want %u), %u (want %u)\n", c0, N, c1, w1, c2, N);
    fails += (c0 != N || c1 != w1 || c2 != N);
    static uint8_t seen[1 << 16];
    memset(seen, 0, sizeof(seen));
    uint32_t bad = 0, first = 0, got = 0;
    for (uint32_t i = 0; i < N; i++) {
      if (tk[i] >= N || seen[tk[i]]++) { if (!bad++) { first = i; got = tk[i]; } }
    }
    fails += suiteReport("tickets are a permutation of 0..N-1", bad, N, first, got, 0);
  }
  {  // saxpy: y = a * x + y, 100000 elements, 391 CTAs x 256 threads
    const uint32_t n = 100000, T = 256, CT = (n + T - 1) / T;
    const float av = 2.5f;
    uint64_t xVa, yVa;
    float *x = arenaAlloc(&a, n * 4, 256, &xVa), *y = arenaAlloc(&a, (n + 64) * 4, 256, &yVa);
    static float want[100000 + 64];
    for (uint32_t i = 0; i < n; i++) {
      x[i] = (float)i * 0.37f + 0.125f;
      y[i] = 1000.0f - (float)i * 0.5f;
      want[i] = fmaf(av, x[i], y[i]);
    }
    for (uint32_t i = n; i < n + 64; i++) { y[i] = -1.0f; want[i] = -1.0f; }
    struct { uint64_t x, y; float a; uint32_t n; } p = {xVa, yVa, av, n};
    GrKernel k = {"saxpy", kKernelSaxpy, sizeof(kKernelSaxpy), {CT, 1, 1}, {T, 1, 1}, 0, 16, 0, &p, sizeof(p)};
    if (grDispatch(ch, &a, tlsVa, &k, &ms)) return -1;
    uint32_t bad = 0, first = 0, got = 0, wbits = 0;
    for (uint32_t i = 0; i < n + 64; i++) {
      uint32_t gb, wb;
      memcpy(&gb, &y[i], 4); memcpy(&wb, &want[i], 4);
      if (gb != wb && !bad++) { first = i; got = gb; wbits = wb; }
    }
    fails += suiteReport("y = fmaf(2.5, x, y), bit-exact", bad, n + 64, first, got, wbits);
    printf("   %.1f MB moved in %.2f ms (sysmem over PCIe, includes submit + poll)\n", n * 12 / 1e6, ms);
  }
  printf("-> suite: %s\n", fails ? "FAILURES" : "ALL OK");
  return fails ? -1 : 0;
}

// compute: golden context, then a compute channel + TURING_COMPUTE_A and kernel launches. nLaunch: 0 = none (object
// only), 1 = EXIT, 2 = EXIT + out[tid]=tid (compute), 4 = those + the two sass.py-scheduled kernels (asm).
// Teardown frees the compute object, then the channel, then the client, each timed, with a GR dump between.
static int cmdCompute(int nLaunch) {
  GpuCtx c; GpuChan ch;
  int rc = -1, haveObj = 0;
  memset(&c, 0, sizeof(c));
  uint32_t savedWin = rd(BAR0_WINDOW);
  if (grFetchInfo()) goto out0;
  if (gGoldenDone) printf("-> golden context already captured this GSP boot (global buffers from %s)\n", kStateFile);
  else if (grGolden()) goto out0;
  printf("-> compute context\n");
  if (ctxCreate(&c)) goto out;
  if (chanCreate(&c, &ch, 0xcafe0020, 17, NV2080_ENGINE_TYPE_GRAPHICS, 0) || grPromote(&c, &ch, 0)) goto out;
  if (rmAlloc(c.hClient, ch.hChan, 0xcafe00c0, TURING_COMPUTE_A, NULL, 0)) goto out;
  haveObj = 1;
  grDump("compute object allocated");
  {
    uint64_t tls;
    uint64_t tlsVa = mapVram(&c, 0x100000, &tls);  // shader local memory: 32 KiB x up to 32 SMs
    if (nLaunch < 0) {
      // Context load only: SET_OBJECT on the compute subchannel (GR must load our context to take it), then a host
      // semaphore release (NVC46F_SEM_*, no WFI) so we know the PBDMA got past it. No QMD, no launch.
      Buf *b = ctxBuf(&c, "sem", 0x1000, 0);
      uint64_t va = mapBufVa(&c, b);
      volatile uint32_t *sem = (uint32_t *)b->va;
      *sem = 0; __sync_synchronize();
      uint32_t *pb = pbBegin(&ch), n = 0;
      pb[n++] = mthd(1, 0x0000, 1); pb[n++] = TURING_COMPUTE_A;                 // SET_OBJECT
      pb[n++] = mthd(0, 0x005c, 5);                                              // SEM_ADDR_LO/HI, PAYLOAD_LO/HI, EXECUTE
      pb[n++] = (uint32_t)va; pb[n++] = (uint32_t)(va >> 32) & 0xff; pb[n++] = 0x5e70b7ec; pb[n++] = 0;
      pb[n++] = 1;                                                               // OPERATION_RELEASE, 32-bit, no WFI
      printf("-> SET_OBJECT TURING_COMPUTE_A only (context load, no launch)\n");
      double t0 = now();
      chanSubmit(&ch, n);
      int ok = waitSem(sem, 0x5e70b7ec, 3.0) == 0;
      printf("   %.2f ms: host semaphore 0x%08x (%s), GP_GET %u\n", (now() - t0) * 1000, *sem, ok ? "released" : "TIMEOUT",
             vramRd(ch.userd + 0x88));
      double t1 = now();
      while (now() - t1 < 0.05) { int r = recvRpc(); if (r > 0) handleEvent(); usleep(200); }
      grDump("after SET_OBJECT + 50 ms");
      if (!ok) goto out;
    }
    if (nLaunch >= 1 && nLaunch < 100) {
      if (grLaunch(&c, &ch, "EXIT", kKernelExit, sizeof(kKernelExit), tlsVa, 32, CHECK_NONE, 32)) goto out;
      grDump("after EXIT");
    }
    if (nLaunch >= 2 && nLaunch < 100 &&
        grLaunch(&c, &ch, "out[tid]=tid", kKernelStoreTid, sizeof(kKernelStoreTid), tlsVa, 32, CHECK_TID, 32)) goto out;
    if (nLaunch == 100 && grSuite(&c, &ch, tlsVa)) goto out;
    if (nLaunch >= 4 && nLaunch < 100) {
      if (grLaunch(&c, &ch, "out[tid]=tid (sass.py scheduled)", kKernelStoreTidAuto, sizeof(kKernelStoreTidAuto), tlsVa,
                   32, CHECK_TID, 32)) goto out;
      if (grLaunch(&c, &ch, "out[i]=i*i+7 for i<20 (sass.py scheduled)", kKernelIotaSq, sizeof(kKernelIotaSq), tlsVa, 32,
                   CHECK_IOTA_SQ, 20)) goto out;
    }
    rc = 0;
  }
out:
  if (c.hClient && haveObj) {
    grDump("before free");
    printf("-> free compute object\n");
    rmFree(c.hClient, ch.hChan, 0xcafe00c0);
    grDump("after compute object free");
    printf("-> free channel\n");
    rmFree(c.hClient, c.hDevice, ch.hChan);
    grDump("after channel free");
  }
  printf("-> free client\n");
  ctxDestroy(&c);
out0:
  wr(BAR0_WINDOW, savedWin); gWin = 0xffffffff;
  return rc;
}

static int attachMain(int argc, char **argv) {
  if (gspAttach()) return 1;
  for (int i = 2; i < argc; i++) {
    int rc = 0;
    if (!strcmp(argv[i], "events")) {
      int r;
      while ((r = recvRpc()) != 0) if (r > 0 && handleEvent()) return 1;
      printf("no more pending events\n");
    } else if (!strcmp(argv[i], "init")) rc = gspInit();
    else if (!strcmp(argv[i], "alloc")) rc = cmdAlloc();
    else if (!strcmp(argv[i], "copy")) rc = cmdCopy();
    else if (!strcmp(argv[i], "vram")) rc = cmdVram();
    else if (!strcmp(argv[i], "grload")) rc = cmdCompute(-1);
    else if (!strcmp(argv[i], "grload-rmsize")) { gMainPromoteRm = 1; rc = cmdCompute(-1); }
    else if (!strcmp(argv[i], "gr0")) rc = cmdCompute(0);
    else if (!strcmp(argv[i], "gr1")) rc = cmdCompute(1);
    else if (!strcmp(argv[i], "compute")) rc = cmdCompute(2);
    else if (!strcmp(argv[i], "asm")) rc = cmdCompute(4);
    else if (!strcmp(argv[i], "suite")) rc = cmdCompute(100);
    else if (!strncmp(argv[i], "compute-retry=", 14)) {
      // Golden failed earlier this GSP boot: FECS_EVENT and PRIV_ACCESS_MAP stay registered at the PAs it used
      // ("compute-retry=<fecs_event_pa>,<pam_pa>"); new VRAM goes above them.
      unsigned long long fe = 0, pam = 0;
      if (sscanf(argv[i] + 14, "%llx,%llx", &fe, &pam) != 2) { printf("usage: compute-retry=<fecs pa>,<pam pa>\n"); return 1; }
      gGoldenRetry = 1; gGr[6].vram = fe; gGr[7].vram = pam;
      gVramNext = alignUp64(pam + 0x80000, 0x1000000);
      rc = cmdCompute(2);
    }
    else { printf("unknown command %s\n", argv[i]); return 1; }
    if (rc) { printf("command %s failed\n", argv[i]); return 1; }
  }
  return 0;
}

int main(int argc, char **argv) {
  int dry = argc > 1 && !strcmp(argv[1], "--dry-run");
  setvbuf(stdout, NULL, _IONBF, 0);
  if (gspOpen()) return 1;

  if (argc == 4 && !strcmp(argv[1], "--dump")) {  // --dump <buffer id> <file>: save a kext DMA buffer (e.g. GSP logs)
    mach_vm_address_t addr = 0; mach_vm_size_t sz = 0;
    kern_return_t kr = IOConnectMapMemory64(gConn, (uint32_t)strtoul(argv[2], NULL, 0), mach_task_self(), &addr, &sz,
                                            kIOMapAnywhere);
    if (kr != KERN_SUCCESS) { fprintf(stderr, "map buffer %s failed 0x%x\n", argv[2], kr); return 1; }
    FILE *f = fopen(argv[3], "wb");
    if (!f || fwrite((void *)addr, 1, sz, f) != sz) { fprintf(stderr, "write %s failed\n", argv[3]); return 1; }
    fclose(f);
    printf("buffer %s: 0x%llx bytes -> %s\n", argv[2], (unsigned long long)sz, argv[3]);
    return 0;
  }
  if (argc >= 2 && !strcmp(argv[1], "--attach")) return attachMain(argc, argv);
  return gspBoot(dry);
}
