// privtest.m: does a kernel with a large private array (indexed at run time) run on the T2000 like on the Intel GPU?
// The simulator's ASTC decoder keeps ~3.5 KB per thread (a DecompressedBlock of 2640 bytes and several smaller arrays).
// Build: xcrun clang -fobjc-arc -framework Foundation -framework Metal tools/xlate/privtest.m -o build/xlate/privtest
// Run:   build/xlate/privtest [words per thread, 700]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        int words = argc > 1 ? atoi(argv[1]) : 700;
        NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void k(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], uint gid [[thread_position_in_grid]]) {\n"
            "  uint a[%d];\n  for (uint i = 0; i < %du; i++) a[i] = in[(gid + i) & 4095u] ^ i;\n"
            "  uint acc = 0;\n  for (uint i = 0; i < 64u; i++) { uint j = (acc + in[(gid * 7u + i) & 4095u]) %% %du; acc = acc * 33u + a[j]; a[(j * 5u + 1u) %% %du] = acc; }\n"
            "  out[gid] = acc;\n}\n", words, words, words, words];
        const NSUInteger N = 4096;
        uint32_t *src_data = malloc(N * 4); uint32_t x = 2463534242u;
        for (NSUInteger i = 0; i < N; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; src_data[i] = x; }
        NSMutableArray<NSData *> *res = [NSMutableArray array]; int rc = 0;
        for (id<MTLDevice> dev in MTLCopyAllDevices()) {
            NSError *e = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
            id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&e];
            if (!ps) { printf("%s: REFUSED %s\n", dev.name.UTF8String, e.localizedDescription.UTF8String); rc = 1; continue; }
            id<MTLBuffer> in = [dev newBufferWithBytes:src_data length:N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> out = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps]; [ce setBuffer:in offset:0 atIndex:0]; [ce setBuffer:out offset:0 atIndex:1];
            [ce dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) { printf("%s: FAILED status %ld (%s)\n", dev.name.UTF8String, (long)cb.status, cb.error.localizedDescription.UTF8String); rc = 1; continue; }
            printf("%s: ran (%d words = %d bytes private per thread)\n", dev.name.UTF8String, words, words * 4);
            [res addObject:[NSData dataWithBytes:out.contents length:N * 4]];
        }
        if (res.count == 2) { BOOL same = [res[0] isEqualToData:res[1]]; printf(same ? "SAME\n" : "MISMATCH\n"); if (!same) rc = 1; }
        return rc;
    }
}
