// texseltest.m: the shape of the iOS simulator wallpaper shader `space::rasterizeBackgroundFragment` (refused by the
// translator 2026-12-19, "owned SampledImage image, sampler, and result types are inconsistent"): one of several textures
// is picked at run time (a switch, then selects) and the one picked is sampled. Run on every Metal device of this Mac as
// a fragment shader drawing a full-screen triangle into a 64x64 target; the T2000's pixels must equal the Intel GPU's.
// Build: xcrun clang -fobjc-arc -framework Foundation -framework Metal tools/xlate/texseltest.m -o build/xlate/texseltest
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSrc = @R"(
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; float2 uv; };
vertex V vs(uint i [[vertex_id]]) { V o; float2 u = float2((i << 1) & 2, i & 2); o.p = float4(u * 2 - 1, 0, 1); o.uv = u; return o; }
struct P { int which; float bias; int n; };
fragment half4 fs(V in [[stage_in]], constant P &p [[buffer(0)]], device atomic_uint *sidev [[buffer(1)]], device uint *side [[buffer(2)]],
                  texture2d<half> a [[texture(0)]], texture2d<half> b [[texture(1)]],
                  texture2d<half> c [[texture(2)]], texture2d<half> d [[texture(3)]]) {
    constexpr sampler s(filter::nearest, address::repeat);
    int which = p.which + int(in.uv.x * 4.0) % 4;
    if (which == 0) return half4(0.25h);
    texture2d<half> t;
    float2 uv = in.uv * (1.0 + p.bias);
    // the branches write device memory, so they stay branches and the texture reaches its sample through a phi
    // (the shape of the simulator's wallpaper shader); without that the compiler turns them into selects
    switch (which) {
        case 2: t = b; side[0] = 1u; break;
        default: t = which == 3 ? c : (which == 4 ? d : a); side[1] = 2u; break;
    }
    for (int i = 0; i < p.n; i++) uv = fract(uv * 1.25 + 0.0625);
    return t.sample(s, uv);
}
)";

int main(void) {
    @autoreleasepool {
        const int W = 64, H = 64, TW = 16;
        NSMutableArray<NSData *> *results = [NSMutableArray array];
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        int rc = 0;
        for (id<MTLDevice> dev in MTLCopyAllDevices()) {
            NSError *e = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&e];
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            id<MTLRenderPipelineState> ps = lib ? [dev newRenderPipelineStateWithDescriptor:pd error:&e] : nil;
            if (!ps) { printf("%s: pipeline REFUSED: %s\n", dev.name.UTF8String, e.localizedDescription.UTF8String); rc = 1; continue; }
            id<MTLTexture> tex[4];
            for (int k = 0; k < 4; k++) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:TW height:TW mipmapped:NO];
                tex[k] = [dev newTextureWithDescriptor:td];
                uint8_t px[TW * TW * 4];
                for (int i = 0; i < TW * TW; i++) { px[4*i] = (uint8_t)(40 * k + i); px[4*i+1] = (uint8_t)(k * 60); px[4*i+2] = (uint8_t)(i * 3 + k); px[4*i+3] = 255; }
                [tex[k] replaceRegion:MTLRegionMake2D(0, 0, TW, TW) mipmapLevel:0 withBytes:px bytesPerRow:TW * 4];
            }
            MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
            rd.usage = MTLTextureUsageRenderTarget; rd.storageMode = MTLStorageModeShared;
            NSMutableData *all = [NSMutableData data];
            id<MTLCommandQueue> q = [dev newCommandQueue];
            for (int which = 0; which < 6; which++) {
                id<MTLTexture> rt = [dev newTextureWithDescriptor:rd];
                id<MTLCommandBuffer> cb = [q commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = rt; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 1, 1); rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                [re setRenderPipelineState:ps];
                struct { int which; float bias; int n; } p = { which, 0.5f, 3 };
                [re setFragmentBytes:&p length:sizeof p atIndex:0];
                id<MTLBuffer> sb = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
                [re setFragmentBuffer:sb offset:0 atIndex:1]; [re setFragmentBuffer:sb offset:16 atIndex:2];
                for (int k = 0; k < 4; k++) [re setFragmentTexture:tex[k] atIndex:k];
                [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [re endEncoding]; [cb commit]; [cb waitUntilCompleted];
                NSMutableData *px = [NSMutableData dataWithLength:W * H * 4];
                [rt getBytes:px.mutableBytes bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                [all appendData:px];
            }
            [results addObject:all]; [names addObject:dev.name];
            printf("%s: ran\n", dev.name.UTF8String);
        }
        if (results.count == 2) {
            const uint8_t *a = results[0].bytes, *b = results[1].bytes; size_t n = results[0].length, bad = 0, first = SIZE_MAX;
            for (size_t i = 0; i < n; i++) if (a[i] != b[i]) { bad++; if (first == SIZE_MAX) first = i; }
            if (bad) printf("MISMATCH: %zu of %zu bytes differ, first at %zu (%u vs %u)\n", bad, n, first, a[first], b[first]);
            else printf("SAME: all %zu bytes equal on both GPUs\n", n);
            if (bad) rc = 1;
        } else rc = 1;
        return rc;
    }
}
