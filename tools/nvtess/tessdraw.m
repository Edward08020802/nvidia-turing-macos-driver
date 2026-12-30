// tessdraw <intel|nvidia> <out.raw>: tessellated drawing the way MoltenVK does it: a vertex shader and a tessellation-control shader as compute
// kernels (stage-in layout, region, threadgroup memory), then drawPatches with the evaluation shader. 6 pictures of 128x128 (triangle and quad
// patches, plain and indexed, three partition modes), RGBA8 one after the other. TEXBUNDLE as in stagein.m.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <objc/message.h>
static id<MTLDevice> pick(BOOL nv) { const char *b = getenv("TEXBUNDLE");
    if (nv && b) { NSBundle *u = [NSBundle bundleWithPath:@(b)]; NSError *e = nil; if (![u loadAndReturnError:&e]) exit(3);
        return ((id (*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"))); }
    for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"Intel"] != nv) return x; return nil; }
static NSString *const SRC = @"#include <metal_stdlib>\nusing namespace metal;\n"
"struct VI { float3 p [[attribute(0)]]; float4 c [[attribute(1)]]; float2 o [[attribute(2)]]; }; struct VO { float4 p; float4 c; };\n"
"kernel void vs(VI v [[stage_in]], uint3 g [[thread_position_in_grid]], uint3 sz [[grid_size]], device VO *o [[buffer(28)]]) { if (any(g >= sz)) return; device VO &r = o[g.y * sz.x + g.x]; r.p = float4(v.p.xy + v.o, 0.5, 1); r.c = v.c; }\n"
"struct TI { float4 p [[attribute(0)]]; float4 c [[attribute(1)]]; }; struct TT { float4 p; float4 c; };\n"
"kernel void tcs(TI in [[stage_in]], uint i [[thread_index_in_threadgroup]], uint pr [[threadgroup_position_in_grid]], constant uint &n [[buffer(29)]], device VO *o [[buffer(28)]], device half *f [[buffer(26)]], threadgroup TT *gi [[threadgroup(0)]]) {\n"
" gi[i].p = in.p; gi[i].c = in.c; threadgroup_barrier(mem_flags::mem_threadgroup); if (i >= n) return; o[pr * n + i].p = gi[i].p; o[pr * n + i].c = gi[(i + 1) % n].c;\n"
" if (i == 0) { uint k = n == 3 ? 4 : 6; for (uint j = 0; j < k; j++) f[pr * k + j] = half(2.5 + j + 3 * pr); } }\n"
"struct FI { float4 p [[position]]; float4 c; }; struct CP { float4 p [[attribute(0)]]; float4 c [[attribute(1)]]; };\n"
"[[patch(triangle, 3)]] vertex FI tet(patch_control_point<CP> q [[stage_in]], float3 t [[position_in_patch]]) { FI r; float3 b = t; r.p = q[0].p * b.x + q[1].p * b.y + q[2].p * b.z; r.p.xy += 0.06 * sin(9 * t.xy); r.c = q[0].c * b.x + q[1].c * b.y + q[2].c * b.z; r.c.b = fract(t.x * 5); return r; }\n"
"[[patch(quad, 4)]] vertex FI teq(patch_control_point<CP> q [[stage_in]], float2 t [[position_in_patch]]) { FI r; r.p = mix(mix(q[0].p, q[1].p, t.x), mix(q[3].p, q[2].p, t.x), t.y); r.p.xy += 0.06 * sin(9 * t.yx); r.c = mix(mix(q[0].c, q[1].c, t.x), mix(q[3].c, q[2].c, t.x), t.y); r.c.b = fract(t.y * 5); return r; }\n"
"fragment float4 fs(FI i [[stage_in]]) { return float4(i.c.rgb, 1); }\n";
int main(int c, char **v) { @autoreleasepool {
    id<MTLDevice> d = pick(!strcmp(v[1], "nvidia")); id<MTLCommandQueue> q = [d newCommandQueue]; NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithSource:SRC options:nil error:&e]; if (!l) { puts(e.description.UTF8String); return 2; }
    FILE *out = fopen(v[2], "wb"); int bad = 0;
    for (int k = 0; k < 6; k++) { const int n = k < 3 ? 3 : 4, idx = k % 3 == 1, patches = 2;
        // vertices: packed float3 + unorm8 colour, at a buffer offset of 8; one offset per instance from another stream
        struct { float p[3]; uint8_t c[4]; } vx[8]; for (int i = 0; i < 8; i++) { const float X[4] = { -.8, -.1, -.1, -.8 }, Y[4] = { -.8, -.8, .1, .1 }; vx[i].p[0] = X[i % n] + (i / n) * .8f; vx[i].p[1] = Y[i % n] + (i / n) * .7f; vx[i].p[2] = 0; for (int j = 0; j < 4; j++) vx[i].c[j] = 60 + 37 * ((i * 3 + j * 5) % 6); }
        id<MTLBuffer> vb = [d newBufferWithLength:512 options:0], ib = [d newBufferWithLength:256 options:0], io = [d newBufferWithLength:64 options:0]; memcpy((char *)vb.contents + 8, vx, sizeof vx); for (int i = 0; i < n * patches; i++) ((uint16_t *)ib.contents)[i + 1] = n * patches - 1 - i; ((float *)io.contents)[1] = .05f; ((float *)io.contents)[2] = .1f;
        id<MTLBuffer> vo = [d newBufferWithLength:4096 options:0], to = [d newBufferWithLength:4096 options:0], tf = [d newBufferWithLength:256 options:0];
        MTLStageInputOutputDescriptor *sd = [MTLStageInputOutputDescriptor new]; sd.attributes[0].format = MTLAttributeFormatFloat3; sd.attributes[0].bufferIndex = 30; sd.attributes[1].format = MTLAttributeFormatUChar4Normalized; sd.attributes[1].offset = 12; sd.attributes[1].bufferIndex = 30; sd.layouts[30].stride = 16; sd.layouts[30].stepRate = 1;
        sd.layouts[30].stepFunction = idx ? MTLStepFunctionThreadPositionInGridXIndexed : MTLStepFunctionThreadPositionInGridX; if (idx) { sd.indexType = MTLIndexTypeUInt16; sd.indexBufferIndex = 27; }
        sd.attributes[2].format = MTLAttributeFormatFloat2; sd.attributes[2].bufferIndex = 29; sd.layouts[29].stride = 8; sd.layouts[29].stepFunction = MTLStepFunctionThreadPositionInGridY; sd.layouts[29].stepRate = 1;
        MTLStageInputOutputDescriptor *s2 = [MTLStageInputOutputDescriptor new]; for (int i = 0; i < 2; i++) { s2.attributes[i].format = MTLAttributeFormatFloat4; s2.attributes[i].offset = 16 * i; s2.attributes[i].bufferIndex = 22; } s2.layouts[22].stride = 32; s2.layouts[22].stepFunction = MTLStepFunctionThreadPositionInGridX; s2.layouts[22].stepRate = 1;
        MTLComputePipelineDescriptor *cd = [MTLComputePipelineDescriptor new]; cd.computeFunction = [l newFunctionWithName:@"vs"]; cd.stageInputDescriptor = sd; id<MTLComputePipelineState> p1 = cd.computeFunction ? [d newComputePipelineStateWithDescriptor:cd options:0 reflection:nil error:&e] : nil;
        cd = [MTLComputePipelineDescriptor new]; cd.computeFunction = [l newFunctionWithName:@"tcs"]; cd.stageInputDescriptor = s2; id<MTLComputePipelineState> p2 = [d newComputePipelineStateWithDescriptor:cd options:0 reflection:nil error:&e];
        MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new]; rd.vertexFunction = [l newFunctionWithName:n == 3 ? @"tet" : @"teq"]; rd.fragmentFunction = [l newFunctionWithName:@"fs"]; rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        MTLVertexDescriptor *vd = [MTLVertexDescriptor new]; for (int i = 0; i < 2; i++) { vd.attributes[i].format = MTLVertexFormatFloat4; vd.attributes[i].offset = 16 * i; vd.attributes[i].bufferIndex = 22; } vd.layouts[22].stride = 32; vd.layouts[22].stepFunction = MTLVertexStepFunctionPerPatchControlPoint; vd.layouts[22].stepRate = 1; rd.vertexDescriptor = vd;
        rd.maxTessellationFactor = 64; rd.tessellationPartitionMode = k % 3 == 0 ? MTLTessellationPartitionModeInteger : k % 3 == 1 ? MTLTessellationPartitionModeFractionalOdd : MTLTessellationPartitionModeFractionalEven; rd.tessellationFactorStepFunction = MTLTessellationFactorStepFunctionPerPatch;
        id<MTLRenderPipelineState> rp = [d newRenderPipelineStateWithDescriptor:rd error:&e]; uint8_t px[128 * 128 * 4]; memset(px, 0, sizeof px);
        if (!p1 || !p2 || !rp) { printf("picture %d: no pipeline: %.160s\n", k, e.description.UTF8String); bad++; fwrite(px, 1, sizeof px, out); continue; }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:128 height:128 mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeManaged; id<MTLTexture> t = [d newTextureWithDescriptor:td];
        id<MTLCommandBuffer> cb = [q commandBuffer]; uint32_t un = n; id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:p1]; [ce setBuffer:vo offset:0 atIndex:28]; [ce setBuffer:vb offset:8 atIndex:30]; [ce setBuffer:io offset:4 atIndex:29]; if (idx) [ce setBuffer:ib offset:2 atIndex:27]; [ce setStageInRegion:MTLRegionMake2D(0, 0, n * patches, 1)]; [ce dispatchThreads:MTLSizeMake(n * patches, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; [ce endEncoding];
        ce = [cb computeCommandEncoder]; [ce setComputePipelineState:p2]; [ce setBuffer:to offset:0 atIndex:28]; [ce setBuffer:tf offset:0 atIndex:26]; [ce setBuffer:vo offset:0 atIndex:22]; [ce setBytes:&un length:4 atIndex:29]; [ce setThreadgroupMemoryLength:128 atIndex:0]; [ce setStageInRegion:MTLRegionMake1D(0, n * patches)]; [ce dispatchThreadgroups:MTLSizeMake(patches, 1, 1) threadsPerThreadgroup:MTLSizeMake(n, 1, 1)]; [ce endEncoding];
        MTLRenderPassDescriptor *ps = [MTLRenderPassDescriptor renderPassDescriptor]; ps.colorAttachments[0].texture = t; ps.colorAttachments[0].loadAction = MTLLoadActionClear; ps.colorAttachments[0].storeAction = MTLStoreActionStore; ps.colorAttachments[0].clearColor = MTLClearColorMake(.1, .1, .1, 1);
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:ps]; [re setRenderPipelineState:rp]; [re setVertexBuffer:to offset:0 atIndex:22]; [re setTessellationFactorBuffer:tf offset:0 instanceStride:0]; [re drawPatches:n patchStart:0 patchCount:patches patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0]; [re endEncoding];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder]; [be synchronizeResource:t]; [be endEncoding]; [cb commit]; [cb waitUntilCompleted]; if (cb.status != MTLCommandBufferStatusCompleted) { printf("picture %d: %s\n", k, cb.error.description.UTF8String); bad++; }
        [t getBytes:px bytesPerRow:512 fromRegion:MTLRegionMake2D(0, 0, 128, 128) mipmapLevel:0]; fwrite(px, 1, sizeof px, out); }
    fclose(out); printf("%d pictures failed\n", bad); return bad != 0; } }
