// pselecttest.m: the partition-table lookup of the simulator's ASTC decoder in a kernel of our own: a pointer chosen by a
// select between one buffer and another buffer plus a computed offset, then indexed and read. On the T2000 the decoder
// faulted the GPU here (2026-12-19) while selecting the same addresses as integers worked.
// Build: xcrun clang -fobjc-arc -framework Foundation -framework Metal tools/xlate/pselecttest.m -o build/xlate/pselecttest
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
static NSString *const kSrc = @R"(
#include <metal_stdlib>
using namespace metal;
struct P { uint texels; uint seed; uint parts; };
__attribute__((noinline)) static uint lookup(device const uchar *tables, device const uchar *zero, constant P &p, uint parts, uint gid) {
    device const uchar *t = parts == 0 ? zero : tables + p.texels * ((parts << 10) - 1024u + p.seed);
    uint acc = 0;
    for (uint i = 0; i < p.texels; i++) acc = acc * 7u + t[i] + gid;
    return acc;
}
kernel void k(device const uchar *tables [[buffer(0)]], device const uchar *zero [[buffer(1)]], constant P &p [[buffer(2)]],
              device uint *out [[buffer(3)]], uint gid [[thread_position_in_grid]]) {
    uint parts = (gid >> 2) % p.parts;
    out[gid] = lookup(tables, zero, p, parts, gid);
}
)";
int main(void) {
    @autoreleasepool {
        const NSUInteger N = 1024, TAB = 1 << 20;
        uint8_t *tab = malloc(TAB), *z = calloc(TAB, 1);
        for (NSUInteger i = 0; i < TAB; i++) tab[i] = (uint8_t)(i * 2654435761u >> 24);
        struct { uint32_t texels, seed, parts; } p = { 16, 5, 3 };
        NSMutableArray<NSData *> *res = [NSMutableArray array]; int rc = 0;
        for (id<MTLDevice> dev in MTLCopyAllDevices()) {
            NSError *e = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&e];
            id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&e];
            if (!ps) { printf("%s: REFUSED %s\n", dev.name.UTF8String, e.localizedDescription.UTF8String); rc = 1; continue; }
            id<MTLBuffer> t = [dev newBufferWithBytes:tab length:TAB options:MTLResourceStorageModeShared];
            id<MTLBuffer> zb = [dev newBufferWithBytes:z length:TAB options:MTLResourceStorageModeShared];
            id<MTLBuffer> out = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps]; [ce setBuffer:t offset:0 atIndex:0]; [ce setBuffer:zb offset:0 atIndex:1];
            [ce setBytes:&p length:sizeof p atIndex:2]; [ce setBuffer:out offset:0 atIndex:3];
            [ce dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) { printf("%s: FAILED status %ld\n", dev.name.UTF8String, (long)cb.status); rc = 1; continue; }
            printf("%s: ran\n", dev.name.UTF8String);
            [res addObject:[NSData dataWithBytes:out.contents length:N * 4]];
        }
        if (res.count == 2) { BOOL same = [res[0] isEqualToData:res[1]]; printf(same ? "SAME\n" : "MISMATCH\n"); if (!same) rc = 1; }
        return rc;
    }
}
