// passgap <intel|nvidia>: render pipelines and passes whose attachments do not match, one line per case (cmp by test.sh).
// Metal draws when a pipeline declares a colour or depth attachment that the pass does not have (the output is dropped), and
// clears and resolves an attachment that no pipeline draws. TEXBUNDLE=<NVMTLDriver.bundle> tries a driver build without installing it.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
static id<MTLDevice> pickdev(int nv) {
    const char *b = getenv("TEXBUNDLE");
    if (nv && b) {
        NSBundle *u = [NSBundle bundleWithPath:@(b)]; NSError *e = nil;
        if (![u loadAndReturnError:&e]) { printf("LOADFAIL %s\n", e.description.UTF8String); exit(3); }
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        return ((id (*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    }
    id<MTLDevice> r = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"Intel"] != nv) r = d;
    return r;
}
static id<MTLDevice> D; static id<MTLCommandQueue> Q; static id<MTLLibrary> L;
enum { S = 64, C8 = MTLPixelFormatRGBA8Unorm, CF = MTLPixelFormatRGBA16Float, DF = MTLPixelFormatDepth32Float, DS = MTLPixelFormatDepth32Float_Stencil8 };
static NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
"struct V { float4 p [[position]]; };\n"   // a quad over the left half (inst 0) or the top half (inst 1), depth z
"vertex V vs(uint i [[vertex_id]], constant float2 &z [[buffer(0)]]) { float2 q = float2(i & 1, i >> 1); V v;"
" v.p = z.y < 0.5 ? float4(q.x - 1, q.y * 2 - 1, z.x, 1) : float4(q.x * 2 - 1, q.y, z.x, 1); return v; }\n"
"struct O1 { float4 a [[color(0)]]; };\nstruct O2 { float4 a [[color(0)]]; float4 b [[color(1)]]; };\n"
"struct O3 { float4 a [[color(0)]]; float4 b [[color(1)]]; float4 c [[color(2)]]; };\n"
"fragment O1 f1(constant float4 &c [[buffer(0)]]) { return { c }; }\n"
"fragment O2 f2(constant float4 &c [[buffer(0)]]) { return { c, c.wzyx }; }\n"
"fragment O3 f3(constant float4 &c [[buffer(0)]]) { return { c, c.wzyx, c.yyxx }; }\n"
"fragment O2 fc(constant float4 &c [[buffer(0)]], device atomic_uint &n [[buffer(1)]]) { atomic_fetch_add_explicit(&n, 1, memory_order_relaxed); return { c, c }; }\n"
"fragment void fn(device atomic_uint &n [[buffer(1)]]) { atomic_fetch_add_explicit(&n, 1, memory_order_relaxed); }\n";
typedef struct { int c[4]; int depth, samples, blend, mask1; const char *fs; } P;
static id<MTLRenderPipelineState> rps(P p) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; NSError *e = nil;
    d.vertexFunction = [L newFunctionWithName:@"vs"]; d.fragmentFunction = [L newFunctionWithName:@(p.fs)];
    for (int i = 0; i < 4; i++) if (p.c[i]) {
        d.colorAttachments[i].pixelFormat = p.c[i];
        if (p.blend) { d.colorAttachments[i].blendingEnabled = YES; d.colorAttachments[i].sourceRGBBlendFactor = d.colorAttachments[i].destinationRGBBlendFactor =
            d.colorAttachments[i].sourceAlphaBlendFactor = d.colorAttachments[i].destinationAlphaBlendFactor = MTLBlendFactorOne; }
        if (i == 1 && p.mask1) d.colorAttachments[i].writeMask = p.mask1 & 15;
    }
    if (p.depth) d.depthAttachmentPixelFormat = p.depth;
    if (p.depth == DS) d.stencilAttachmentPixelFormat = DS;
    d.rasterSampleCount = p.samples ?: 1;
    id s = [D newRenderPipelineStateWithDescriptor:d error:&e];
    if (!s) printf("PSOFAIL %.100s ", e.localizedDescription.UTF8String);
    return s;
}
static id<MTLTexture> tex(int f, int type, int samples, int levels, int layers) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new]; d.textureType = type; d.pixelFormat = f; d.width = d.height = S; d.sampleCount = samples ?: 1;
    d.mipmapLevelCount = levels ?: 1; d.arrayLength = layers ?: 1; d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; d.storageMode = MTLStorageModePrivate;
    return [D newTextureWithDescriptor:d];
}
static id<MTLTexture> t2(int f) { return tex(f, MTLTextureType2D, 1, 1, 1); }
static int go(id<MTLCommandBuffer> c) {
    dispatch_semaphore_t s = dispatch_semaphore_create(0); [c addCompletedHandler:^(id<MTLCommandBuffer> x) { dispatch_semaphore_signal(s); }]; [c commit];
    if (dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 5000000000ll))) { printf("TIMEOUT "); return 1; }
    if (c.status == MTLCommandBufferStatusError) { printf("CBERROR %.80s ", c.error.localizedDescription.UTF8String); return 1; }
    return 0;
}
static void show(const char *n, id<MTLTexture> t, int slice, int level) {   // the four quadrants' middles: both quads, left, top, none
    const int w = S >> level, f = (int)t.pixelFormat, bpp = f == CF ? 8 : 4, row = w * bpp;
    id<MTLBuffer> b = [D newBufferWithLength:row * w options:MTLResourceStorageModeShared]; memset(b.contents, 0xEE, b.length);
    id<MTLCommandBuffer> c = [Q commandBuffer]; id<MTLBlitCommandEncoder> e = [c blitCommandEncoder];
    [e copyFromTexture:t sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, w, 1) toBuffer:b destinationOffset:0
        destinationBytesPerRow:row destinationBytesPerImage:row * w options:f == DS ? MTLBlitOptionDepthFromDepthStencil : 0];
    [e endEncoding]; if (go(c)) return;
    printf(" %s", n); const uint8_t *p = b.contents;
    for (int k = 0; k < 4; k++) { const uint8_t *q = p + (k / 2 ? w * 3 / 4 : w / 4) * row + (k % 2 ? w * 3 / 4 : w / 4) * bpp;
        if (f == DF || f == DS) printf(" %.3f", *(const float *)q); else { printf(" "); for (int i = 0; i < bpp; i++) printf("%02x", q[i]); } }
}
static MTLRenderPassDescriptor *rpd(id<MTLTexture> const c[3], id<MTLTexture> ds, int load) {
    MTLRenderPassDescriptor *r = [MTLRenderPassDescriptor new];
    for (int i = 0; i < 3; i++) if (c[i]) { r.colorAttachments[i].texture = c[i]; r.colorAttachments[i].loadAction = load ? MTLLoadActionLoad : MTLLoadActionClear;
        r.colorAttachments[i].storeAction = MTLStoreActionStore; r.colorAttachments[i].clearColor = MTLClearColorMake(.2 + .2 * i, 0, .4, 1); }
    if (ds) { r.depthAttachment.texture = ds; r.depthAttachment.loadAction = load ? MTLLoadActionLoad : MTLLoadActionClear; r.depthAttachment.clearDepth = .5; r.depthAttachment.storeAction = MTLStoreActionStore;
        if (ds.pixelFormat == DS) { r.stencilAttachment.texture = ds; r.stencilAttachment.loadAction = MTLLoadActionClear; r.stencilAttachment.clearStencil = 3; r.stencilAttachment.storeAction = MTLStoreActionStore; } }
    return r;
}
static void draw(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> p, int top, float z, float r, float g, float b, float a) {
    if (p) [e setRenderPipelineState:p];
    float v[2] = { z, top }, c[4] = { r, g, b, a }; [e setVertexBytes:v length:8 atIndex:0]; [e setFragmentBytes:c length:16 atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
static id<MTLDepthStencilState> dss(int cmp, int write, int stencil) {
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new]; d.depthCompareFunction = cmp; d.depthWriteEnabled = write;
    if (stencil) { MTLStencilDescriptor *s = [MTLStencilDescriptor new]; s.stencilCompareFunction = MTLCompareFunctionEqual; d.frontFaceStencil = d.backFaceStencil = s; }
    return [D newDepthStencilStateWithDescriptor:d];
}
#define PASS(rp, body) do { id<MTLCommandBuffer> cb = [Q commandBuffer]; id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp]; body; [e endEncoding]; if (go(cb)) return; } while (0)
static const P P2 = { { C8, C8 }, 0, 1, 0, 0, "f2" }, P1 = { { C8 }, 0, 1, 0, 0, "f1" };
static const char *N[] = { "both present", "colour 1 missing", "colour 0 missing", "middle of three missing", "all colours missing, depth drawn", "pipeline draws none of the pass", "depth missing, test never",
    "depth missing, less+write", "colour 1 and depth missing", "gap, full, gap with blending", "gap after a full pipeline", "4x, colour 1 missing, resolve", "4x, colour 1 not drawn, cleared and resolved",
    "mip level 1 not drawn, cleared", "array slice 1 not drawn, cleared", "write mask and blending on the missing one", "load, colour 1 missing", "stencil missing, test equal", "no attachments at all, counts",
    "missing colour, fragments still run", "parallel encoder, colour 1 missing", "two float formats, colour 0 missing", "4x, depth missing", "4x array slice 1 not drawn, cleared and resolved", "whole texture cleared under a smaller area",
    "depth not drawn, cleared", "depth cleared alone, stencil kept", "depth not drawn, then drawn", "slice not drawn, then drawn" };
static void run(int i) {
    id<MTLTexture> a = t2(C8), b = t2(C8), c = t2(C8), z = t2(DF), nul = nil;
    P p = P2; id<MTLTexture> T[3] = { a, b, nil };
    switch (i) {
    case 0: PASS(rpd(T, nil, 0), draw(e, rps(p), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); show("b", b, 0, 0); break;
    case 1: T[1] = nil; PASS(rpd(T, nil, 0), draw(e, rps(p), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); break;
    case 2: T[0] = nil; PASS(rpd(T, nil, 0), draw(e, rps(p), 0, 0, 1, .5, .25, .75)); show("b", b, 0, 0); break;
    case 3: p = (P){ { C8, C8, C8 }, 0, 1, 0, 0, "f3" }; T[1] = nil; T[2] = c; PASS(rpd(T, nil, 0), draw(e, rps(p), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); show("c", c, 0, 0); break;
    case 4: p.depth = DF; T[0] = T[1] = nil; PASS(rpd(T, z, 0), [e setDepthStencilState:dss(MTLCompareFunctionLess, 1, 0)]; draw(e, rps(p), 0, .25, 1, 1, 1, 1)); show("z", z, 0, 0); break;
    case 5: T[0] = nil; PASS(rpd(T, nil, 0), draw(e, rps(P1), 0, 0, 1, .5, .25, .75)); show("b", b, 0, 0); break;
    case 6: p = P1; p.depth = DF; T[1] = nil; PASS(rpd(T, nil, 0), [e setDepthStencilState:dss(MTLCompareFunctionNever, 0, 0)]; draw(e, rps(p), 0, .5, 1, .5, .25, .75)); show("a", a, 0, 0); break;
    case 7: p = P1; p.depth = DF; T[1] = nil; PASS(rpd(T, nil, 0), [e setDepthStencilState:dss(MTLCompareFunctionLess, 1, 0)]; draw(e, rps(p), 0, .5, 1, .5, .25, .75); draw(e, nil, 1, .7, 0, 1, 0, 1)); show("a", a, 0, 0); break;
    case 8: p.depth = DF; T[1] = nil; PASS(rpd(T, nil, 0), [e setDepthStencilState:dss(MTLCompareFunctionLess, 1, 0)]; draw(e, rps(p), 0, .5, 1, .5, .25, .75)); show("a", a, 0, 0); break;
    case 9: { p.blend = 1; P q = P1; q.blend = 1; T[1] = nil; id g = rps(p), f = rps(q); PASS(rpd(T, nil, 0), draw(e, g, 0, 0, .1, .1, .1, 0); draw(e, f, 1, 0, .2, 0, 0, 0); draw(e, g, 0, 0, 0, .3, 0, 0)); show("a", a, 0, 0); break; }
    case 10: { P q = P1; id g = rps(p), f = rps(q); T[1] = nil; PASS(rpd(T, nil, 0), draw(e, f, 0, 0, 1, 0, 0, 1); draw(e, g, 1, 0, 0, 1, 0, 1)); show("a", a, 0, 0); break; }
    case 11: { p.samples = 4; id<MTLTexture> m = tex(C8, MTLTextureType2DMultisample, 4, 1, 1); id<MTLTexture> M[3] = { m, nil, nil }; MTLRenderPassDescriptor *r = rpd(M, nil, 0); r.colorAttachments[0].resolveTexture = a;
        r.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve; PASS(r, draw(e, rps(p), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); break; }
    case 12: { P q = P1; q.samples = 4; id<MTLTexture> M[3] = { tex(C8, MTLTextureType2DMultisample, 4, 1, 1), tex(C8, MTLTextureType2DMultisample, 4, 1, 1), nil }; MTLRenderPassDescriptor *r = rpd(M, nil, 0);
        for (int k = 0; k < 2; k++) { r.colorAttachments[k].resolveTexture = k ? b : a; r.colorAttachments[k].storeAction = MTLStoreActionStoreAndMultisampleResolve; }
        PASS(r, draw(e, rps(q), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); show("b", b, 0, 0); break; }
    case 13: { id<MTLTexture> m = tex(C8, MTLTextureType2D, 1, 2, 1); T[0] = tex(C8, MTLTextureType2D, 1, 2, 1); T[1] = m; MTLRenderPassDescriptor *r = rpd(T, nil, 0); r.colorAttachments[0].level = r.colorAttachments[1].level = 1;
        PASS(r, draw(e, rps(P1), 0, 0, 1, .5, .25, .75)); show("a1", T[0], 0, 1); show("b1", m, 0, 1); break; }
    case 14: { id<MTLTexture> m = tex(C8, MTLTextureType2DArray, 1, 1, 3); T[1] = m; for (int s = 0; s < 3; s++) { id<MTLTexture> U[3] = { m, nil, nil }; MTLRenderPassDescriptor *r = rpd(U, nil, 0); r.colorAttachments[0].slice = s; r.colorAttachments[0].clearColor = MTLClearColorMake(1, 1, 1, 1); PASS(r, (void)0); }
        MTLRenderPassDescriptor *r = rpd(T, nil, 0); r.colorAttachments[1].slice = 1; PASS(r, draw(e, rps(P1), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); for (int s = 0; s < 3; s++) show("b", m, s, 0); break; }
    case 15: p.blend = 1; p.mask1 = 16 | 5; T[1] = nil; PASS(rpd(T, nil, 0), draw(e, rps(p), 0, 0, .1, .5, .25, 0)); show("a", a, 0, 0); break;
    case 16: T[1] = nil; PASS(rpd(T, nil, 0), draw(e, rps(P1), 1, 0, 0, 1, 0, 1)); PASS(rpd(T, nil, 1), draw(e, rps(p), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); break;
    case 17: p = P1; p.depth = DS; T[1] = nil; PASS(rpd(T, nil, 0), [e setDepthStencilState:dss(MTLCompareFunctionAlways, 0, 1)]; [e setStencilReferenceValue:9]; draw(e, rps(p), 0, .5, 1, .5, .25, .75)); show("a", a, 0, 0); break;
    case 18: case 19: { id<MTLBuffer> n = [D newBufferWithLength:4 options:MTLResourceStorageModeShared]; *(uint32_t *)n.contents = 0; p.fs = "fc"; if (i == 19) T[1] = nil; else T[0] = T[1] = nil; MTLRenderPassDescriptor *r = rpd(T, nil, 0);
        if (i == 18) { r.renderTargetWidth = r.renderTargetHeight = S; r.defaultRasterSampleCount = 1; } PASS(r, [e setFragmentBuffer:n offset:0 atIndex:1]; draw(e, rps(p), 0, 0, 1, .5, .25, .75)); printf(" n %u", *(uint32_t *)n.contents); if (i == 19) show("a", a, 0, 0); break; }
    case 20: { T[1] = nil; id g = rps(p); id<MTLCommandBuffer> cb = [Q commandBuffer]; id<MTLParallelRenderCommandEncoder> pe = [cb parallelRenderCommandEncoderWithDescriptor:rpd(T, nil, 0)]; id e0 = [pe renderCommandEncoder], e1 = [pe renderCommandEncoder];
        draw(e0, g, 0, 0, 1, .5, .25, .75); draw(e1, g, 1, 0, 0, 1, 0, 1); [e0 endEncoding]; [e1 endEncoding]; [pe endEncoding]; if (go(cb)) return; show("a", a, 0, 0); break; }
    case 21: p.c[0] = CF; T[0] = nil; PASS(rpd(T, nil, 0), draw(e, rps(p), 0, 0, 1, .5, .25, .75)); show("b", b, 0, 0); break;
    case 22: { p = P1; p.samples = 4; p.depth = DF; id<MTLTexture> M[3] = { tex(C8, MTLTextureType2DMultisample, 4, 1, 1), nil, nil }; MTLRenderPassDescriptor *r = rpd(M, nil, 0); r.colorAttachments[0].resolveTexture = a;
        r.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve; PASS(r, [e setDepthStencilState:dss(MTLCompareFunctionLess, 1, 0)]; draw(e, rps(p), 0, .5, 1, .5, .25, .75)); show("a", a, 0, 0); break; }
    case 23: { P q = P1; q.samples = 4; id<MTLTexture> ar = tex(C8, MTLTextureType2DArray, 1, 1, 2); id<MTLTexture> M[3] = { tex(C8, MTLTextureType2DMultisample, 4, 1, 1), tex(C8, MTLTextureType2DMultisample, 4, 1, 1), nil };
        MTLRenderPassDescriptor *r = rpd(M, nil, 0); r.colorAttachments[1].resolveTexture = ar; r.colorAttachments[1].resolveSlice = 1; r.colorAttachments[1].storeAction = MTLStoreActionMultisampleResolve; PASS(r, draw(e, rps(q), 0, 0, 1, .5, .25, .75)); show("b1", ar, 1, 0); break; }
    case 24: { MTLRenderPassDescriptor *r = rpd(T, nil, 0); r.renderTargetWidth = r.renderTargetHeight = 32; PASS(r, draw(e, rps(P1), 0, 0, 1, .5, .25, .75)); show("b", b, 0, 0); break; }
    case 25: T[1] = nil; PASS(rpd(T, z, 0), draw(e, rps(P1), 0, 0, 1, .5, .25, .75)); show("a", a, 0, 0); show("z", z, 0, 0); break;
    case 26: { id<MTLTexture> ds = t2(DS); id<MTLTexture> N0[3] = { nil }; PASS(rpd(N0, ds, 0), (void)0); MTLRenderPassDescriptor *r = rpd(N0, ds, 0); r.stencilAttachment.texture = nil; r.depthAttachment.clearDepth = .75; PASS(r, (void)0);
        T[1] = nil; PASS(rpd(T, nil, 0), (void)0); r = rpd(T, ds, 1); r.stencilAttachment.loadAction = MTLLoadActionLoad; p = P1; p.depth = DS; PASS(r, [e setDepthStencilState:dss(MTLCompareFunctionLess, 0, 1)]; [e setStencilReferenceValue:3]; draw(e, rps(p), 0, .6, 1, .5, .25, .75));
        show("a", a, 0, 0); show("z", ds, 0, 0); break; }
    case 27: { P q = P1; q.depth = DF; T[1] = nil; id g = rps(P1), f = rps(q); PASS(rpd(T, z, 0), draw(e, g, 0, 0, 1, 0, 0, 1); [e setRenderPipelineState:f]; [e setDepthStencilState:dss(MTLCompareFunctionLess, 1, 0)]; draw(e, f, 1, .3, 0, 1, 0, 1); draw(e, f, 0, .4, 0, 0, 1, 1)); show("a", a, 0, 0); show("z", z, 0, 0); break; }
    case 28: { id<MTLTexture> m = tex(C8, MTLTextureType2DArray, 1, 1, 2); T[1] = m; MTLRenderPassDescriptor *r = rpd(T, nil, 0); r.colorAttachments[1].slice = 1; id g = rps(P1), f = rps(P2);
        PASS(r, draw(e, g, 0, 0, 1, 0, 0, 1); draw(e, f, 1, 0, 0, 1, 0, 1); draw(e, g, 0, 0, 0, 0, 1, 1)); show("a", a, 0, 0); show("b1", m, 1, 0); break; }
    }
    (void)nul;
}
int main(int ac, char **av) { @autoreleasepool {
    setvbuf(stdout, 0, _IOLBF, 0); D = pickdev(!strcmp(av[1], "nvidia")); if (!D) return 3; Q = [D newCommandQueue]; NSError *er = nil; L = [D newLibraryWithSource:src options:nil error:&er];
    if (!L) { printf("LIBFAIL %s\n", er.localizedDescription.UTF8String); return 3; }
    const int n = sizeof N / sizeof *N, from = ac > 2 ? atoi(av[2]) : 0, to = ac > 3 ? atoi(av[3]) : n;
    for (int i = from; i < to && i < n; i++) @autoreleasepool { printf("%2d %-46s", i, N[i]); fflush(stdout); run(i); printf("\n"); }
    printf("DONE\n"); } return 0; }
