// stagein <intel|nvidia> <first> <last>: compute kernels with [[stage_in]], as MoltenVK runs vertex and tessellation-control shaders.
// Every case prints "<n> <name>: <hash of the output>  <first values>", so two GPUs can be compared line by line (test.sh).
// Covered: all attribute formats, attribute and buffer offsets, regions with an origin (direct and from a buffer), the grid
// size/origin inputs, instance and constant step functions, step rates, index buffers of both widths, dynamic threadgroup
// memory and samplers (both make the driver translate the kernel again), and what a following kernel finds bound.
// TEXBUNDLE=<NVMTLDriver.bundle> loads that build of the driver into this process only.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <objc/message.h>
#include <objc/runtime.h>

static id<MTLDevice> dev; static id<MTLCommandQueue> q; static int gCase, gFirst, gLast;

static id<MTLDevice> pick(BOOL nv) {
    const char *b = getenv("TEXBUNDLE");
    if (nv && b) {
        NSBundle *u = [NSBundle bundleWithPath:@(b)]; NSError *e = nil;
        if (![u loadAndReturnError:&e]) { printf("LOADFAIL %s\n", e.description.UTF8String); exit(3); }
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        return ((id (*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    }
    for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"Intel"] != nv) return x;
    return nil;
}
static uint8_t rnd(uint32_t i) { i = i * 2654435761u ^ (i >> 7); i ^= i >> 13; i *= 1597334677u; return (uint8_t)(i >> 24); }
static id<MTLBuffer> data(NSUInteger n) { id<MTLBuffer> b = [dev newBufferWithLength:n options:MTLResourceStorageModeShared]; uint8_t *p = b.contents; for (uint32_t i = 0; i < n; i++) p[i] = rnd(i); return b; }
// finite floats of ordinary size, for the 32-bit float formats
static id<MTLBuffer> floats(NSUInteger n) { id<MTLBuffer> b = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared]; float *p = b.contents; for (uint32_t i = 0; i < n; i++) p[i] = (float)rnd(i * 3) - 100.f + rnd(i) / 256.f; return b; }
static id<MTLLibrary> lib(NSString *src) { NSError *e = nil; id<MTLLibrary> l = [dev newLibraryWithSource:[@"#include <metal_stdlib>\nusing namespace metal;\n" stringByAppendingString:src] options:nil error:&e];
    if (!l) printf("   library: %s\n", e.localizedDescription.UTF8String); return l; }
static id<MTLComputePipelineState> mkpipe(id<MTLLibrary> l, NSString *name, MTLStageInputOutputDescriptor *sd) {
    id<MTLFunction> fn = [l newFunctionWithName:name]; MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
    if (fn) { d.computeFunction = fn; d.stageInputDescriptor = sd; } else { printf("   no function %s\n", name.UTF8String); return nil; }
    NSError *e = nil; id<MTLComputePipelineState> p = [dev newComputePipelineStateWithDescriptor:d options:0 reflection:nil error:&e];
    if (!p) printf("   pipeline: %.200s\n", e.localizedDescription.UTF8String); return p; }
static BOOL want(void) { gCase++; return gCase > gFirst && gCase <= gLast; }
static void result(NSString *name, id<MTLBuffer> out, NSUInteger words, BOOL isFloat, BOOL ok) {
    if (!ok) { printf("%d %s: NO RESULT\n", gCase, name.UTF8String); return; }
    const uint32_t *w = out.contents; uint64_t h = 1469598103934665603ull;
    for (NSUInteger i = 0; i < words; i++) {
        uint32_t v = w[i]; if (isFloat) { float f; memcpy(&f, &v, 4); v = isnan(f) ? 0x7fc00000u : (uint32_t)(int32_t)lrintf(f * 1024.f); }   // 1/1024 is finer than any 8- or 10-bit step
        h = (h ^ v) * 1099511628211ull; }
    printf("%d %s: %016llx ", gCase, name.UTF8String, h);
    for (int i = 0; i < 6; i++) { if (isFloat) { float f; memcpy(&f, w + i, 4); printf(" %.4g", f); } else printf(" %u", w[i]); } printf("\n"); fflush(stdout); }
static BOOL finish(id<MTLCommandBuffer> cb) { [cb commit]; [cb waitUntilCompleted]; if (cb.status == MTLCommandBufferStatusCompleted) return YES; printf("   command buffer: %s\n", cb.error.description.UTF8String); return NO; }
static id<MTLBuffer> outbuf(NSUInteger words) { id<MTLBuffer> b = [dev newBufferWithLength:words * 4 options:MTLResourceStorageModeShared]; memset(b.contents, 0xee, words * 4); return b; }

typedef struct { int fmt; const char *name; int size, align, cls; } Fmt;   // cls 0 float, 1 uint, 2 int, 3 the 32-bit floats
static const Fmt F[] = {
    {1,"UChar2",2,1,1},{2,"UChar3",3,1,1},{3,"UChar4",4,1,1},{4,"Char2",2,1,2},{5,"Char3",3,1,2},{6,"Char4",4,1,2},
    {7,"UChar2N",2,1,0},{8,"UChar3N",3,1,0},{9,"UChar4N",4,4,0},{10,"Char2N",2,1,0},{11,"Char3N",3,1,0},{12,"Char4N",4,1,0},
    {13,"UShort2",4,2,1},{14,"UShort3",6,2,1},{15,"UShort4",8,2,1},{16,"Short2",4,2,2},{17,"Short3",6,2,2},{18,"Short4",8,2,2},
    {19,"UShort2N",4,2,0},{20,"UShort3N",6,2,0},{21,"UShort4N",8,2,0},{22,"Short2N",4,2,0},{23,"Short3N",6,2,0},{24,"Short4N",8,2,0},
    {25,"Half2",4,4,4},{26,"Half3",6,2,4},{27,"Half4",8,4,4},{28,"Float",4,4,3},{29,"Float2",8,4,3},{30,"Float3",12,4,3},{31,"Float4",16,4,3},
    {32,"Int",4,4,2},{33,"Int2",8,4,2},{34,"Int3",12,4,2},{35,"Int4",16,4,2},{36,"UInt",4,4,1},{37,"UInt2",8,4,1},{38,"UInt3",12,4,1},{39,"UInt4",16,4,1},
    {40,"Int1010102N",4,4,0},{41,"UInt1010102N",4,4,0},{42,"UChar4N_BGRA",4,4,0},{45,"UChar",1,1,1},{46,"Char",1,1,2},{47,"UCharN",1,1,0},{48,"CharN",1,1,0},
    {49,"UShort",2,2,1},{50,"Short",2,2,2},{51,"UShortN",2,2,0},{52,"ShortN",2,2,0},{53,"Half",2,2,4} };
enum { NF = sizeof F / sizeof *F };

static NSString *const kTypes[3] = { @"float4", @"uint4", @"int4" };
int main(int c, char **v) { @autoreleasepool {
    const BOOL nv = c > 1 && !strcmp(v[1], "nvidia"); gFirst = c > 2 ? atoi(v[2]) : 0; gLast = c > 3 ? atoi(v[3]) : 100000;
    dev = pick(nv); if (!dev) { puts("no such GPU"); return 2; } q = [dev newCommandQueue];
    id<MTLBuffer> bytes = data(1 << 16), fl = floats(1 << 14);
    // halves without NaN/Inf: clear the top exponent bit
    id<MTLBuffer> hf = data(1 << 16); for (int i = 0; i < 1 << 15; i++) ((uint16_t *)hf.contents)[i] &= 0xbfff;

    // 1. formats x attribute offsets, with a region origin and a buffer offset that is no multiple of 16
    for (int f = 0; f < NF; f++) for (int k = 0; k < 3; k++) @autoreleasepool {
        const int t = F[f].cls == 1 ? 1 : F[f].cls == 2 ? 2 : 0, ao = k == 0 ? 0 : k == 1 ? F[f].align : 8 + 3 * F[f].align;
        if (!want()) continue;
        NSString *n = [NSString stringWithFormat:@"format %s at %d", F[f].name, ao];
        id<MTLLibrary> l = lib([NSString stringWithFormat:@"struct V { %@ a [[attribute(0)]]; };\nkernel void k(V v [[stage_in]], device %@ *o [[buffer(0)]], uint3 g [[thread_position_in_grid]]) { o[g.x] = v.a; }", kTypes[t], kTypes[t]]);
        MTLStageInputOutputDescriptor *sd = [MTLStageInputOutputDescriptor new];
        sd.attributes[0].format = (MTLAttributeFormat)F[f].fmt; sd.attributes[0].offset = ao; sd.attributes[0].bufferIndex = 1;
        sd.layouts[1].stride = 40; sd.layouts[1].stepFunction = MTLStepFunctionThreadPositionInGridX; sd.layouts[1].stepRate = 1;
        id<MTLComputePipelineState> p = mkpipe(l, @"k", sd); id<MTLBuffer> o = outbuf(256);
        BOOL ok = p != nil;
        if (ok) { id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:p]; [e setBuffer:o offset:0 atIndex:0];
            [e setBuffer:F[f].cls == 3 ? fl : F[f].cls == 4 ? hf : bytes offset:k * 20 atIndex:1];
            [e setStageInRegion:MTLRegionMake1D(k * 5, 64)];
            [e dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [e endEncoding]; ok = finish(cb); }
        result(n, o, 256, t == 0, ok);
    }
    // 2. a vertex shader as MoltenVK writes it: two streams (per vertex and per instance) at high buffer indices, the grid size
    NSString *vs = @"struct V { float4 p [[attribute(0)]]; float3 n [[attribute(1)]]; float4 i [[attribute(4)]]; };\nstruct O { float4 p; packed_float3 n; uint id; float4 i; };\n"
        "kernel void k(V v [[stage_in]], constant float4 &u [[buffer(2)]], uint3 g [[thread_position_in_grid]], uint3 sz [[grid_size]], uint3 og [[grid_origin]], device O *o [[buffer(28)]]) {\n"
        " device O &r = o[g.y * sz.x + g.x]; if (any(g >= sz)) return; r.p = v.p * u; r.n = v.n; r.id = sz.x * 65536 + sz.y * 256 + og.x * 16 + og.y; r.i = v.i; }";
    for (int k = 0; k < 12; k++) @autoreleasepool {
        if (!want()) continue;
        const int idx = k % 3, off = (k / 3) * 4, wide = idx == 2;   // idx: none, 16-bit, 32-bit indices
        NSString *n = [NSString stringWithFormat:@"vertex kernel, %s, buffers at +%d, instance rate %d", idx == 0 ? "no indices" : wide ? "32-bit indices" : "16-bit indices", off, 1 + k / 6];
        MTLStageInputOutputDescriptor *sd = [MTLStageInputOutputDescriptor new];
        sd.attributes[0].format = MTLAttributeFormatFloat4; sd.attributes[0].offset = 0; sd.attributes[0].bufferIndex = 30;
        sd.attributes[1].format = MTLAttributeFormatInt1010102Normalized; sd.attributes[1].offset = 16; sd.attributes[1].bufferIndex = 30;
        sd.attributes[4].format = MTLAttributeFormatFloat4; sd.attributes[4].offset = 4; sd.attributes[4].bufferIndex = 29;
        sd.layouts[30].stride = 20; sd.layouts[30].stepFunction = idx ? MTLStepFunctionThreadPositionInGridXIndexed : MTLStepFunctionThreadPositionInGridX; sd.layouts[30].stepRate = 1;
        sd.layouts[29].stride = 24; sd.layouts[29].stepFunction = MTLStepFunctionThreadPositionInGridY; sd.layouts[29].stepRate = 1 + k / 6;
        if (idx) { sd.indexType = wide ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16; sd.indexBufferIndex = 27; }
        id<MTLComputePipelineState> p = mkpipe(lib(vs), @"k", sd); id<MTLBuffer> o = outbuf(24 * 5 * 12); BOOL ok = p != nil;
        id<MTLBuffer> ib = [dev newBufferWithLength:1024 options:0]; for (int i = 0; i < 200; i++) { if (wide) ((uint32_t *)ib.contents)[i] = (i * 7) % 50; else ((uint16_t *)ib.contents)[i] = (i * 7) % 50; }
        if (ok) { id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder]; float u[4] = { 1, 2, 3, 4 };
            [e setComputePipelineState:p]; [e setBuffer:o offset:0 atIndex:28]; [e setBytes:u length:16 atIndex:2];
            [e setBuffer:fl offset:off atIndex:30]; [e setBuffer:fl offset:off * 3 atIndex:29]; if (idx) [e setBuffer:ib offset:wide ? off : off / 2 atIndex:27];
            [e setStageInRegion:MTLRegionMake2D(k % 4, k % 5, 24, 5)];
            [e dispatchThreads:MTLSizeMake(24, 5, 1) threadsPerThreadgroup:MTLSizeMake(24, 1, 1)]; [e endEncoding]; ok = finish(cb); }
        result(n, o, 24 * 5 * 12, YES, ok);
        if (ok) { const uint32_t *w = o.contents; printf("   sizes %x %x\n", w[7], w[12 * 119 + 7]); }
    }
    // 3. the region from a buffer, at aligned and unaligned offsets, with an indirect dispatch
    for (int k = 0; k < 4; k++) @autoreleasepool {
        if (!want()) continue;
        MTLStageInputOutputDescriptor *sd = [MTLStageInputOutputDescriptor new];
        sd.attributes[0].format = MTLAttributeFormatFloat4; sd.attributes[0].bufferIndex = 30; sd.attributes[1].format = MTLAttributeFormatFloat3; sd.attributes[1].offset = 4; sd.attributes[1].bufferIndex = 30;
        sd.attributes[4].format = MTLAttributeFormatFloat4; sd.attributes[4].bufferIndex = 30;
        sd.layouts[30].stride = 16; sd.layouts[30].stepFunction = MTLStepFunctionThreadPositionInGridX; sd.layouts[30].stepRate = 1;
        id<MTLComputePipelineState> p = mkpipe(lib(vs), @"k", sd); id<MTLBuffer> o = outbuf(32 * 2 * 12); BOOL ok = p != nil;
        const int at = k * 12; id<MTLBuffer> in = [dev newBufferWithLength:256 options:0]; const uint32_t rg[6] = { 3, 1, 0, 32, 2, 1 }, dg[3] = { 4, 2, 1 };
        memcpy((char *)in.contents + at, rg, sizeof rg); memcpy((char *)in.contents + 128, dg, sizeof dg);
        if (ok) { id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder]; float u[4] = { 1, 1, 1, 1 };
            [e setComputePipelineState:p]; [e setBuffer:o offset:0 atIndex:28]; [e setBytes:u length:16 atIndex:2]; [e setBuffer:fl offset:8 atIndex:30];
            [e setStageInRegionWithIndirectBuffer:in indirectBufferOffset:at];
            [e dispatchThreadgroupsWithIndirectBuffer:in indirectBufferOffset:128 threadsPerThreadgroup:MTLSizeMake(8, 1, 1)]; [e endEncoding]; ok = finish(cb); }
        result([NSString stringWithFormat:@"region from a buffer at +%d", at], o, 32 * 2 * 12, YES, ok);
        if (ok) printf("   sizes %x\n", ((uint32_t *)o.contents)[7]);
    }
    // 4. a tessellation-control shader: per-patch threadgroups, inputs gathered in dynamic threadgroup memory; then a second length
    NSString *tcs = @"struct I { float4 p [[attribute(0)]]; float4 c [[attribute(1)]]; };\nstruct T { float4 p; float4 c; };\nstruct O { float4 p; float4 c; };\n"
        "kernel void k(I in [[stage_in]], uint inv [[thread_index_in_threadgroup]], uint prim [[threadgroup_position_in_grid]], device O *o [[buffer(28)]], device half4 *f [[buffer(26)]], threadgroup T *gl_in [[threadgroup(0)]]) {\n"
        " gl_in[inv].p = in.p; gl_in[inv].c = in.c; threadgroup_barrier(mem_flags::mem_threadgroup); if (inv >= 4) return;\n"
        " o[prim * 4 + inv].p = gl_in[inv].p + gl_in[(inv + 1) & 3].p; o[prim * 4 + inv].c = gl_in[inv ^ 1].c; if (inv == 0) f[prim] = half4(gl_in[2].c); }";
    for (int k = 0; k < 4; k++) @autoreleasepool {
        if (!want()) continue;
        MTLStageInputOutputDescriptor *sd = [MTLStageInputOutputDescriptor new];
        sd.attributes[0].format = MTLAttributeFormatFloat4; sd.attributes[0].bufferIndex = 22; sd.attributes[1].format = MTLAttributeFormatFloat4; sd.attributes[1].offset = 20; sd.attributes[1].bufferIndex = 22;
        sd.layouts[22].stride = 40; sd.layouts[22].stepFunction = k & 1 ? MTLStepFunctionThreadPositionInGridXIndexed : MTLStepFunctionThreadPositionInGridX; sd.layouts[22].stepRate = 1;
        if (k & 1) { sd.indexType = MTLIndexTypeUInt32; sd.indexBufferIndex = 19; }
        id<MTLComputePipelineState> p = mkpipe(lib(tcs), @"k", sd); id<MTLBuffer> o = outbuf(16 * 4 * 8), fb = outbuf(64), ib = [dev newBufferWithLength:512 options:0]; for (int i = 0; i < 128; i++) ((uint32_t *)ib.contents)[i] = (i * 5) % 64;
        BOOL ok = p != nil;
        if (ok) { id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:p]; [e setBuffer:o offset:0 atIndex:28]; [e setBuffer:fb offset:0 atIndex:26]; [e setBuffer:fl offset:k * 4 atIndex:22]; [e setBuffer:ib offset:k * 4 atIndex:19];
            [e setThreadgroupMemoryLength:k < 2 ? 128 : 256 atIndex:0]; [e setStageInRegion:MTLRegionMake1D(0, 64)];
            [e dispatchThreadgroups:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)]; [e endEncoding]; ok = finish(cb); }
        result([NSString stringWithFormat:@"control shader %s, %d bytes per group", k & 1 ? "indexed" : "plain", k < 2 ? 128 : 256], o, 16 * 4 * 8, YES, ok);
    }
    // 5. a sampler (the driver makes a variant for its state) in a vertex kernel; and the bindings the next kernel finds
    for (int k = 0; k < 4; k++) @autoreleasepool {
        if (!want()) continue;
        id<MTLLibrary> l = lib(@"struct V { float2 uv [[attribute(0)]]; float3 n [[attribute(1)]]; };\nkernel void k(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], uint g [[thread_position_in_grid]], device float4 *o [[buffer(0)]]) { o[g] = t.sample(s, v.uv * 0.01 + 0.0017, level(0)) + float4(v.n, 0); }\n"
            "kernel void after(device float4 *o [[buffer(0)]], device const float *a [[buffer(30)]], device const float *b [[buffer(29)]], device const float *d [[buffer(28)]], device const float *m [[buffer(7)]], uint g [[thread_position_in_grid]]) { o[g + 64] = float4(a[g], b[g], d[g], m[g]); }");
        MTLStageInputOutputDescriptor *sd = [MTLStageInputOutputDescriptor new];
        sd.attributes[0].format = MTLAttributeFormatFloat2; sd.attributes[0].bufferIndex = 7; sd.attributes[1].format = MTLAttributeFormatShort3Normalized; sd.attributes[1].offset = 10; sd.attributes[1].bufferIndex = 7;
        sd.layouts[7].stride = 16; sd.layouts[7].stepFunction = MTLStepFunctionThreadPositionInGridX; sd.layouts[7].stepRate = 1;
        id<MTLComputePipelineState> p = mkpipe(l, @"k", sd), p2 = mkpipe(l, @"after", nil); BOOL ok = p && p2; id<MTLBuffer> o = outbuf(512);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO]; td.storageMode = MTLStorageModeManaged;
        id<MTLTexture> tx = [dev newTextureWithDescriptor:td]; [tx replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:bytes.contents bytesPerRow:64];
        MTLSamplerDescriptor *s = [MTLSamplerDescriptor new]; s.minFilter = s.magFilter = MTLSamplerMinMagFilterNearest; s.sAddressMode = s.tAddressMode = k & 1 ? MTLSamplerAddressModeRepeat : MTLSamplerAddressModeClampToEdge; s.normalizedCoordinates = YES;
        if (ok) { id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setBuffer:o offset:0 atIndex:0]; [e setBuffer:fl offset:16 atIndex:30]; [e setBuffer:fl offset:32 atIndex:29]; [e setBuffer:fl offset:48 atIndex:28]; [e setBuffer:fl offset:k & 2 ? 16 : 0 atIndex:7];
            [e setTexture:tx atIndex:0]; [e setSamplerState:[dev newSamplerStateWithDescriptor:s] atIndex:0];
            [e setComputePipelineState:p]; [e dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [e setComputePipelineState:p2]; [e dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [e endEncoding]; ok = finish(cb); }
        result([NSString stringWithFormat:@"sampler %d, then a kernel with the same buffers", k], o, 512, YES, ok);
    }
    printf("DONE %d cases\n", gCase); return 0;
} }
