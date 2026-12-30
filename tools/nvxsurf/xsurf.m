// xsurf.m: two processes sharing one IOSurface on the T2000, the way the iOS simulator's renderer (SimMetalHost) and its
// compositor (SimRenderServer) do, or an app and WindowServer: a WRITER draws into part of the surface on the GPU, a READER
// that keeps its own texture over the same surface copies the whole surface out on the GPU and compares it with what the
// writer drew so far. Black or stale areas in the simulator (2026-12-19) came with "family VRAM import refused ...
// private image + copies" in both processes, so the private-copy path is what this exercises (NVMTL_NO_SURFACE_SHARE=1).
//
// Build: xcrun clang -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -framework IOKit \
//          tools/nvxsurf/xsurf.m -o build/nvxsurf/xsurf && codesign -f -s - build/nvxsurf/xsurf
// Run:   build/nvxsurf/xsurf [steps 40] [WxH 640x480] [blit|draw] [bundle]
//        bundle: a copy of NVMTLDriver.bundle loaded into both processes (default: the installed driver, through Metal).
//        The children get the environment as it is: set NVMTL_PROCESS_ENV=1 NVMTL_NO_SURFACE_SHARE=1 for private copies,
//        XSURF_W_ENV / XSURF_R_ENV ("K=V K=V") add knobs to the writer / reader only (mixed set-ups).
//        XSURF_SCHEDULED=1 lets the reader start at the writer's scheduled callback, before completion.
#include "device.h"
#import <IOSurface/IOSurface.h>
#include <spawn.h>
#include <crt_externs.h>

static int W = 640, H = 480;

static NSString *const kShader =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct V { float4 p [[position]]; };\n"
     "vertex V vs(uint i [[vertex_id]]) { V o; float2 u = float2((i << 1) & 2, i & 2); o.p = float4(u * 2 - 1, 0, 1); return o; }\n"
     "fragment float4 fs(constant float4 &c [[buffer(0)]]) { return c; }\n";

// one child: "w" draws what it is told, "r" keeps the model of what was drawn and checks it against a GPU copy of the surface
static int child(char role, uint32_t sid, const char *mode, const char *bundle) {
    @autoreleasepool {
        id<MTLDevice> dev = open_device(bundle);
        if (!dev) { printf("ERR no T2000 device\n"); return 1; }
        IOSurfaceRef s = IOSurfaceLookup(sid);
        if (!s) { printf("ERR IOSurfaceLookup %u\n", sid); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
        id<MTLTexture> t = [dev newTextureWithDescriptor:td iosurface:s plane:0];   // kept for the whole run, as a compositor keeps its layer's
        if (!t) { printf("ERR texture over the surface\n"); return 1; }
        id<MTLRenderPipelineState> ps = nil;
        if (role == 'w' && !strcmp(mode, "draw")) {
            NSError *e = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:kShader options:nil error:&e];
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            ps = lib ? [dev newRenderPipelineStateWithDescriptor:pd error:&e] : nil;
            if (!ps) { printf("ERR pipeline: %s\n", e.description.UTF8String); return 1; }
        }
        uint32_t *model = calloc((size_t)W * H, 4);
        id<MTLBuffer> rb = [dev newBufferWithLength:(size_t)W * H * 4 options:MTLResourceStorageModeShared];
        printf("ready %s\n", dev.name.UTF8String);
        char line[256];
        while (fgets(line, sizeof line, stdin)) {
            unsigned x, y, w, h, v;
            if (sscanf(line, "fill %u %u %u %u %x", &x, &y, &w, &h, &v) == 5) {
                if (x + w > (unsigned)W || y + h > (unsigned)H) { printf("ERR rect\n"); continue; }
                for (unsigned j = y; j < y + h; j++) for (unsigned i = x; i < x + w; i++) model[(size_t)j * W + i] = v;
                if (role == 'r') { printf("ok\n"); continue; }
                id<MTLCommandBuffer> cb = [q commandBuffer];
                if (ps) {
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                    [re setRenderPipelineState:ps];
                    [re setScissorRect:(MTLScissorRect){ x, y, w, h }];
                    float c[4] = { ((v >> 16) & 255) / 255.f, ((v >> 8) & 255) / 255.f, (v & 255) / 255.f, ((v >> 24) & 255) / 255.f };
                    [re setFragmentBytes:c length:sizeof c atIndex:0];
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [re endEncoding];
                } else {
                    id<MTLBuffer> src = [dev newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModeShared];
                    uint32_t *p = src.contents; for (size_t k = 0; k < (size_t)w * h; k++) p[k] = v;
                    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
                    [be copyFromBuffer:src sourceOffset:0 sourceBytesPerRow:w * 4 sourceBytesPerImage:(size_t)w * h * 4
                            sourceSize:MTLSizeMake(w, h, 1) toTexture:t destinationSlice:0 destinationLevel:0
                     destinationOrigin:MTLOriginMake(x, y, 0)];
                    [be endEncoding];
                }
                if (getenv("XSURF_SCHEDULED")) {
                    [cb addScheduledHandler:^(id<MTLCommandBuffer> buffer) {
                        printf("ok scheduled\n");
                    }];
                    [cb commit]; [cb waitUntilCompleted];
                    if (cb.status != MTLCommandBufferStatusCompleted) return 1;
                } else {
                    [cb commit]; [cb waitUntilCompleted];
                    printf(cb.status == MTLCommandBufferStatusCompleted ? "ok\n" : "ERR command buffer %ld\n", (long)cb.status);
                }
            } else if (!strncmp(line, "check", 5)) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
                [be copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                           toBuffer:rb destinationOffset:0 destinationBytesPerRow:(size_t)W * 4 destinationBytesPerImage:(size_t)W * H * 4];
                [be endEncoding]; [cb commit]; [cb waitUntilCompleted];
                const uint32_t *got = rb.contents;
                size_t bad = 0, black = 0, first = SIZE_MAX;
                for (size_t k = 0; k < (size_t)W * H; k++) if (got[k] != model[k]) { if (first == SIZE_MAX) first = k; bad++; if (!got[k]) black++; }
                if (!bad) printf("ok 0\n");
                else printf("bad %zu black %zu first (%zu,%zu) got %08x want %08x\n", bad, black, first % W, first / W, got[first], model[first]);
            } else if (!strncmp(line, "cpucheck", 8)) {   // the same comparison through a CPU lock of the surface
                IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
                const uint8_t *base = IOSurfaceGetBaseAddress(s); size_t row = IOSurfaceGetBytesPerRow(s), bad = 0, first = SIZE_MAX;
                for (int j = 0; j < H; j++) for (int i = 0; i < W; i++) {
                    uint32_t g = ((const uint32_t *)(base + (size_t)j * row))[i];
                    if (g != model[(size_t)j * W + i]) { if (first == SIZE_MAX) first = (size_t)j * W + i; bad++; }
                }
                IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
                if (!bad) printf("ok 0\n"); else printf("bad %zu first (%zu,%zu)\n", bad, first % W, first / W);
            } else if (!strncmp(line, "quit", 4)) break;
        }
        return 0;
    }
}

typedef struct { pid_t pid; FILE *in, *out; } proc;

static int spawn(proc *p, const char *self, char role, uint32_t sid, const char *mode, const char *bundle, const char *extra) {
    int a[2], b[2];
    if (pipe(a) || pipe(b)) return -1;
    posix_spawn_file_actions_t fa; posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, a[0], 0); posix_spawn_file_actions_adddup2(&fa, b[1], 1);
    posix_spawn_file_actions_addclose(&fa, a[1]); posix_spawn_file_actions_addclose(&fa, b[0]);
    char r[2] = { role, 0 }, sids[16], ws[32]; snprintf(sids, sizeof sids, "%u", sid); snprintf(ws, sizeof ws, "%dx%d", W, H);
    char *argv[] = { (char *)self, "--child", r, sids, ws, (char *)mode, (char *)(bundle ? bundle : ""), NULL };
    // the child's environment: ours plus its own extra "K=V K=V"
    NSMutableArray *env = [NSMutableArray array];
    for (char **e = *_NSGetEnviron(); *e; e++) [env addObject:@(*e)];
    if (extra && *extra) for (NSString *kv in [@(extra) componentsSeparatedByString:@" "]) if (kv.length) [env addObject:kv];
    char **envp = calloc(env.count + 1, sizeof *envp);
    for (NSUInteger i = 0; i < env.count; i++) envp[i] = strdup([env[i] UTF8String]);
    int rc = posix_spawn(&p->pid, self, &fa, NULL, argv, envp);
    close(a[0]); close(b[1]);
    p->in = fdopen(a[1], "w"); p->out = fdopen(b[0], "r"); setvbuf(p->in, NULL, _IOLBF, 0);
    return rc;
}

static int ask(proc *p, const char *cmd, char *reply, size_t n) {
    fprintf(p->in, "%s\n", cmd); fflush(p->in);
    if (!fgets(reply, (int)n, p->out)) { snprintf(reply, n, "EOF"); return -1; }
    reply[strcspn(reply, "\n")] = 0;
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc > 1 && !strcmp(argv[1], "--child")) {
        sscanf(argv[4], "%dx%d", &W, &H);
        return child(argv[2][0], (uint32_t)strtoul(argv[3], NULL, 10), argv[5], argv[6]);
    }
    @autoreleasepool {
        const int steps = argc > 1 ? atoi(argv[1]) : 40;
        if (argc > 2) sscanf(argv[2], "%dx%d", &W, &H);
        const char *mode = argc > 3 ? argv[3] : "blit", *bundle = argc > 4 ? argv[4] : NULL;
        NSDictionary *props = @{ (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H), (id)kIOSurfaceBytesPerElement: @4,
                                 (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'), @"IOSurfaceIsGlobal": @YES };
        IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        if (!s) { printf("FAIL IOSurfaceCreate\n"); return 2; }
        IOSurfaceLock(s, 0, NULL); memset(IOSurfaceGetBaseAddress(s), 0, IOSurfaceGetAllocSize(s)); IOSurfaceUnlock(s, 0, NULL);
        const uint32_t sid = IOSurfaceGetID(s);
        uint32_t pathsize = 4096; char self[4096]; _NSGetExecutablePath(self, &pathsize);
        proc wr, rd; char rep[256];
        if (spawn(&wr, self, 'w', sid, mode, bundle, getenv("XSURF_W_ENV")) || spawn(&rd, self, 'r', sid, mode, bundle, getenv("XSURF_R_ENV"))) { printf("FAIL spawn\n"); return 2; }
        fgets(rep, sizeof rep, wr.out); printf("writer: %s", rep);
        fgets(rep, sizeof rep, rd.out); printf("reader: %s", rep);
        printf("%d steps, %dx%d, writer %s, surface %u, NO_SURFACE_SHARE=%s W_ENV=%s R_ENV=%s\n", steps, W, H, mode, sid,
               getenv("NVMTL_NO_SURFACE_SHARE") ?: "-", getenv("XSURF_W_ENV") ?: "-", getenv("XSURF_R_ENV") ?: "-");
        srandom(7);
        int bad = 0, cpubad = 0;
        for (int i = 0; i < steps; i++) {
            unsigned x, y, w, h, v = 0xFF000000u | ((uint32_t)(i + 1) * 0x9E3779B1u & 0xFFFFFFu);
            if (i == 0) { x = y = 0; w = W; h = H; }                  // the first frame covers everything, as a fresh layer
            else { w = 1 + random() % (W / 2); h = 1 + random() % (H / 2); x = random() % (W - w + 1); y = random() % (H - h + 1); }
            char cmd[128]; snprintf(cmd, sizeof cmd, "fill %u %u %u %u %08x", x, y, w, h, v);
            ask(&wr, cmd, rep, sizeof rep); if (strncmp(rep, "ok", 2)) { printf("step %d writer: %s\n", i, rep); bad++; break; }
            ask(&rd, cmd, rep, sizeof rep);
            ask(&rd, "check", rep, sizeof rep);
            if (strncmp(rep, "ok", 2)) { bad++; if (bad <= 8) printf("step %2d rect %4u,%4u %4ux%-4u GPU read: %s\n", i, x, y, w, h, rep); }
            if (getenv("XSURF_CPU")) {
                ask(&rd, "cpucheck", rep, sizeof rep);
                if (strncmp(rep, "ok", 2)) { cpubad++; if (cpubad <= 4) printf("step %2d CPU read: %s\n", i, rep); }
            }
        }
        ask(&wr, "quit", rep, sizeof rep); ask(&rd, "quit", rep, sizeof rep);
        int st; waitpid(wr.pid, &st, 0); waitpid(rd.pid, &st, 0);
        printf("%s: %d of %d GPU reads wrong%s\n", bad ? "FAIL" : "PASS", bad, steps, getenv("XSURF_CPU") ? [[NSString stringWithFormat:@", %d CPU reads wrong", cpubad] UTF8String] : "");
        CFRelease(s);
        return (bad || cpubad) ? 1 : 0;
    }
}
