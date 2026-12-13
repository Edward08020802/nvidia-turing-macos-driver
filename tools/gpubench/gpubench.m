// gpubench: a repeatable game-shaped Metal load for the P15 (T2000 through nullmoth vs Intel UHD 630).
// Each frame: depth-tested instanced cubes with per-pixel lighting + a full-screen post pass, at W x H.
//   gpubench [--dev nv|intel] [--frames N] [--inst K] [--size WxH] [--present] [--inflight F] [--csv file]
//   --present  draws into a CAMetalLayer window (the real game path: frame must reach the Intel-driven panel)
//              otherwise renders offscreen (GPU + driver only).
// Prints: fps (wall), cpu ms/frame (encode+commit on the main thread), gpu ms/frame (GPUEnd-GPUStart),
// frame-time p50/p95/p99/max and the number of frames over 2x the median ("hitches").
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <simd/simd.h>
#include <mach/mach_time.h>
#include <stdatomic.h>

static NSString *kSrc = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 pos [[position]]; float3 n; float3 wp; float3 col; };\n"
"struct U { float4x4 vp; float t; uint side; };\n"
"constant float3 kCube[36] = {\n"
"  {-1,-1, 1},{ 1,-1, 1},{ 1, 1, 1},{-1,-1, 1},{ 1, 1, 1},{-1, 1, 1},\n"
"  { 1,-1,-1},{-1,-1,-1},{-1, 1,-1},{ 1,-1,-1},{-1, 1,-1},{ 1, 1,-1},\n"
"  {-1,-1,-1},{-1,-1, 1},{-1, 1, 1},{-1,-1,-1},{-1, 1, 1},{-1, 1,-1},\n"
"  { 1,-1, 1},{ 1,-1,-1},{ 1, 1,-1},{ 1,-1, 1},{ 1, 1,-1},{ 1, 1, 1},\n"
"  {-1, 1, 1},{ 1, 1, 1},{ 1, 1,-1},{-1, 1, 1},{ 1, 1,-1},{-1, 1,-1},\n"
"  {-1,-1,-1},{ 1,-1,-1},{ 1,-1, 1},{-1,-1,-1},{ 1,-1, 1},{-1,-1, 1}};\n"
"constant float3 kN[6] = {{0,0,1},{0,0,-1},{-1,0,0},{1,0,0},{0,1,0},{0,-1,0}};\n"
"vertex V vs(uint vid [[vertex_id]], uint iid [[instance_id]], constant U &u [[buffer(0)]]) {\n"
"  uint x = iid % u.side, y = (iid / u.side) % u.side, z = iid / (u.side * u.side);\n"
"  float3 c = (float3(x, y, z) - float(u.side) * 0.5) * 3.0;\n"
"  float a = u.t + float(iid) * 0.01;\n"
"  float2x2 r = float2x2(cos(a), -sin(a), sin(a), cos(a));\n"
"  float3 p = kCube[vid]; p.xz = r * p.xz; float3 n = kN[vid / 6]; n.xz = r * n.xz;\n"
"  V o; o.wp = c + p; o.pos = u.vp * float4(o.wp, 1); o.n = n;\n"
"  o.col = 0.5 + 0.5 * cos(float3(0, 2, 4) + float(iid) * 0.37); return o; }\n"
"fragment float4 fs(V i [[stage_in]], constant U &u [[buffer(0)]]) {\n"
"  float3 n = normalize(i.n); float3 acc = 0.1 * i.col;\n"
"  for (int k = 0; k < 8; k++) {\n"
"    float3 lp = float3(sin(u.t + k) * 40, 30 + k * 3, cos(u.t * 0.7 + k) * 40);\n"
"    float3 l = lp - i.wp; float d = length(l); l /= d;\n"
"    float3 h = normalize(l + normalize(float3(0, 0, 60) - i.wp));\n"
"    acc += i.col * max(dot(n, l), 0.0) * 300.0 / (d * d) + pow(max(dot(n, h), 0.0), 32.0) * 0.3; }\n"
"  return float4(acc, 1); }\n"
"struct Q { float4 pos [[position]]; float2 uv; };\n"
"vertex Q pvs(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2, vid & 2);\n"
"  Q o; o.pos = float4(p * 2 - 1, 0, 1); o.uv = float2(p.x, 1 - p.y); return o; }\n"
"fragment float4 pfs(Q i [[stage_in]], texture2d<float> s [[texture(0)]]) {\n"
"  constexpr sampler sm(filter::linear, address::clamp_to_edge);\n"
"  float3 c = 0; float2 px = 1.0 / float2(s.get_width(), s.get_height());\n"
"  for (int k = -2; k <= 2; k++) c += s.sample(sm, i.uv + float2(k, k) * px).rgb;\n"
"  c /= 5; c = c / (1 + c); return float4(pow(c, 1.0 / 2.2), 1); }\n";

typedef struct { simd_float4x4 vp; float t; uint32_t side; } U;

static simd_float4x4 vpm(float aspect, float t)
{
    float f = 1.0f / tanf(0.5f), zn = 1.0f, zf = 400.0f;
    simd_float4x4 P = {{{f / aspect, 0, 0, 0}, {0, f, 0, 0}, {0, 0, zf / (zn - zf), -1}, {0, 0, zn * zf / (zn - zf), 0}}};
    float a = t * 0.2f; simd_float3 eye = {sinf(a) * 70, 25, cosf(a) * 70};
    simd_float3 fw = simd_normalize(-eye), up = {0, 1, 0}, s = simd_normalize(simd_cross(fw, up)), u = simd_cross(s, fw);
    simd_float4x4 V = {{{s.x, u.x, -fw.x, 0}, {s.y, u.y, -fw.y, 0}, {s.z, u.z, -fw.z, 0},
                        {-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(fw, eye), 1}}};
    return simd_mul(P, V);
}

static double now_ms(void)
{
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

int main(int argc, const char **argv)
{
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool {
        const char *dev = "nv"; int frames = 600, side = 22, W = 1920, H = 1080, present = 0, inflight = 3, draws = 1; const char *csv = NULL;
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--dev") && i + 1 < argc) dev = argv[++i];
            else if (!strcmp(argv[i], "--frames") && i + 1 < argc) frames = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--inst") && i + 1 < argc) side = (int)lround(cbrt(atof(argv[++i])));
            else if (!strcmp(argv[i], "--size") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &W, &H);
            else if (!strcmp(argv[i], "--present")) present = 1;
            else if (!strcmp(argv[i], "--inflight") && i + 1 < argc) inflight = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--csv") && i + 1 < argc) csv = argv[++i];
            else if (!strcmp(argv[i], "--draws") && i + 1 < argc) draws = atoi(argv[++i]);
            else { fprintf(stderr, "usage: gpubench [--dev nv|intel] [--frames N] [--inst K] [--size WxH] [--present] [--inflight F] [--draws D] [--csv f]\n"); return 2; }
        }
        id<MTLDevice> d = nil;
        for (id<MTLDevice> x in MTLCopyAllDevices()) {
            BOOL nv = [x.name rangeOfString:@"Quadro" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                      [x.name rangeOfString:@"NVIDIA" options:NSCaseInsensitiveSearch].location != NSNotFound;
            if ((!strcmp(dev, "nv") && nv) || (!strcmp(dev, "intel") && !nv)) { d = x; break; }
        }
        if (!d) { fprintf(stderr, "gpubench: no %s device\n", dev); return 2; }
        printf("device: %s  %dx%d  %d instances in %d draws  %s  inflight %d  frames %d\n", d.name.UTF8String, W, H, side * side * side,
               draws, present ? "PRESENT (window)" : "offscreen", inflight, frames);

        NSError *err = nil;
        double tc = now_ms();
        id<MTLLibrary> lib = [d newLibraryWithSource:kSrc options:nil error:&err];
        if (!lib) { fprintf(stderr, "compile: %s\n", err.description.UTF8String); return 3; }
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float; pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> scene = [d newRenderPipelineStateWithDescriptor:pd error:&err];
        MTLRenderPipelineDescriptor *pp = [MTLRenderPipelineDescriptor new];
        pp.vertexFunction = [lib newFunctionWithName:@"pvs"]; pp.fragmentFunction = [lib newFunctionWithName:@"pfs"];
        pp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> post = [d newRenderPipelineStateWithDescriptor:pp error:&err];
        if (!scene || !post) { fprintf(stderr, "pipeline: %s\n", err.description.UTF8String); return 3; }
        printf("shader+pipelines: %.0f ms\n", now_ms() - tc);
        MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new];
        dsd.depthCompareFunction = MTLCompareFunctionLess; dsd.depthWriteEnabled = YES;
        id<MTLDepthStencilState> ds = [d newDepthStencilStateWithDescriptor:dsd];

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> hdr = [d newTextureWithDescriptor:td];
        td.pixelFormat = MTLPixelFormatDepth32Float; td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> depth = [d newTextureWithDescriptor:td];
        td.pixelFormat = MTLPixelFormatBGRA8Unorm; td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> offOut = [d newTextureWithDescriptor:td];

        CAMetalLayer *layer = nil; NSWindow *win = nil;
        if (present) {
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            CGFloat sc = NSScreen.mainScreen.backingScaleFactor;
            win = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 80, W / sc, H / sc)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
            win.title = @"gpubench";
            layer = [CAMetalLayer layer]; layer.device = d; layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            layer.drawableSize = CGSizeMake(W, H); layer.framebufferOnly = YES; layer.maximumDrawableCount = 3;
            layer.displaySyncEnabled = getenv("GPUBENCH_VSYNC") != NULL;
            win.contentView.wantsLayer = YES; win.contentView.layer = layer;
            [win makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES]; [NSApp finishLaunching];
            for (int i = 0; i < 20; i++) [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }

        id<MTLCommandQueue> q = [d newCommandQueue];
        dispatch_semaphore_t sem = dispatch_semaphore_create(inflight);
        double *gpu = calloc(frames, sizeof(double)), *ft = calloc(frames, sizeof(double)), *cpu = calloc(frames, sizeof(double));
        __block _Atomic int gpuErr = 0;
        double t0 = now_ms(), prev = t0;
        for (int f = 0; f < frames; f++) {
            @autoreleasepool {
                if (present) { NSEvent *e; while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES])) [NSApp sendEvent:e]; }
                dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                double c0 = now_ms();
                U u = { vpm((float)W / H, f / 60.0f), f / 60.0f, (uint32_t)side };
                id<MTLCommandBuffer> cb = [q commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = hdr; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0.02, 0.02, 0.05, 1); rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.depthAttachment.texture = depth; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.clearDepth = 1;
                rp.depthAttachment.storeAction = MTLStoreActionDontCare;
                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
                [e setRenderPipelineState:scene]; [e setDepthStencilState:ds]; [e setCullMode:MTLCullModeBack];
                [e setFrontFacingWinding:MTLWindingCounterClockwise];
                [e setVertexBytes:&u length:sizeof u atIndex:0]; [e setFragmentBytes:&u length:sizeof u atIndex:0];
                if (draws <= 1) [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:side * side * side];
                else {   // game-shaped: many small draws, new constants before each (what GL/D3D titles do)
                    int total = side * side * side, per = (total + draws - 1) / draws;
                    for (int b = 0; b < total; b += per) {
                        U v = u; v.t = u.t + b * 1e-6f;
                        [e setVertexBytes:&v length:sizeof v atIndex:0]; [e setFragmentBytes:&v length:sizeof v atIndex:0];
                        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:MIN(per, total - b) baseInstance:b];
                    }
                }
                [e endEncoding];
                id<CAMetalDrawable> dr = present ? [layer nextDrawable] : nil;
                MTLRenderPassDescriptor *pr = [MTLRenderPassDescriptor renderPassDescriptor];
                pr.colorAttachments[0].texture = dr ? dr.texture : offOut; pr.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                pr.colorAttachments[0].storeAction = MTLStoreActionStore;
                e = [cb renderCommandEncoderWithDescriptor:pr];
                [e setRenderPipelineState:post]; [e setFragmentTexture:hdr atIndex:0];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [e endEncoding];
                if (dr) [cb presentDrawable:dr];
                double *slot = &gpu[f];
                [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
                    if (b.error) atomic_store(&gpuErr, 1);
                    *slot = (b.GPUEndTime - b.GPUStartTime) * 1000.0;
                    dispatch_semaphore_signal(sem);
                }];
                [cb commit];
                double c1 = now_ms(); cpu[f] = c1 - c0; ft[f] = c1 - prev; prev = c1;
            }
        }
        [q.commandBuffer commit];
        for (int i = 0; i < inflight; i++) dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        double total = now_ms() - t0;
        for (int i = 0; i < inflight; i++) dispatch_semaphore_signal(sem);   // back to its start value before release
        if (atomic_load(&gpuErr)) printf("WARNING: a command buffer reported an error\n");
        // skip the first 30 frames (warm-up) for the statistics
        int skip = frames > 60 ? 30 : 0, n = frames - skip;
        double *s = malloc(n * sizeof(double)); memcpy(s, ft + skip, n * sizeof(double)); qsort(s, n, sizeof(double), cmpd);
        double g = 0, c = 0; for (int i = skip; i < frames; i++) { g += gpu[i]; c += cpu[i]; }
        int hitch = 0; for (int i = 0; i < n; i++) if (s[i] > 2 * s[n / 2]) hitch++;
        printf("fps %.1f   cpu %.2f ms/frame   gpu %.2f ms/frame   frame p50 %.2f p95 %.2f p99 %.2f max %.2f ms   hitches(>2x p50) %d\n",
               frames / (total / 1000.0), c / n, g / n, s[n / 2], s[(int)(n * 0.95)], s[(int)(n * 0.99)], s[n - 1], hitch);
        if (csv) { FILE *fp = fopen(csv, "w"); if (fp) { fprintf(fp, "frame,frame_ms,cpu_ms,gpu_ms\n");
            for (int i = 0; i < frames; i++) fprintf(fp, "%d,%.3f,%.3f,%.3f\n", i, ft[i], cpu[i], gpu[i]); fclose(fp); } }
        if (win) [win close];
    }
    return 0;
}
