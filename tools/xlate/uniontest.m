// uniontest.m: the shape of Apple's simulator ASTC decoder (`astc`, refused by the translator 2026-12-19) in a kernel of
// our own: a 16-byte block in a private union, filled by one vector store, read by a helper that is not inlined as a
// 64-bit word, as four 16-bit halves at byte 8 and as single bytes at computed offsets (also passed on to a second helper).
// The same source runs on every Metal device of this Mac; the T2000's output must equal the Intel GPU's (Apple's driver).
// Build: xcrun clang -fobjc-arc -framework Foundation -framework Metal tools/xlate/uniontest.m -o build/xlate/uniontest
// Run:   build/xlate/uniontest            (with DYLD_INSERT_LIBRARIES=/usr/local/lib/libgpuprefer.dylib
//                                          GPUPREFER_XLATE=<translator dylib> NVMTL_PROCESS_ENV=1 NVMTL_SPVCACHE_OFF=1 to try a build)
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSrc = @R"(
#include <metal_stdlib>
using namespace metal;
union Block { uint4 v; ulong2 l; ushort4 h[2]; uchar b[16]; };

__attribute__((noinline)) static uint bits(const thread uchar *p, uint start, uint count, uint salt) {
    uint acc = salt;
    for (uint i = 0; i < count; i++) {
        uint bit = start + i * 3;
        uint byte = (bit >> 3) & 15;
        acc = acc * 33u + (uint)p[byte] + ((uint)p[(byte + 1) & 15] << 8);
    }
    return acc;
}

__attribute__((noinline)) static uint decode(const thread Block *blk, uint seed) {
    ulong q = *(const thread ulong *)blk;
    ushort4 h = ((const thread ushort4 *)blk)[1];
    uint acc = (uint)q ^ (uint)(q >> 32) ^ (uint)h.x ^ ((uint)h.w << 16);
    const thread uchar *b = (const thread uchar *)blk;
    for (uint i = 0; i < 12; i++) {
        uint off = (seed + i * 7u + (acc & 3u)) & 15u;
        acc = acc * 31u + (uint)b[off] + ((uint)b[(off + 1u) & 15u] << 4);
    }
    return acc ^ bits(b, seed & 63u, 9u + (seed & 7u), acc);
}

kernel void k(device const uint4 *in [[buffer(0)]], device uint *out [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
    Block blk;
    blk.v = in[gid];
    out[gid] = decode(&blk, gid);
}
)";

int main(void) {
    @autoreleasepool {
        const NSUInteger N = 4096;
        uint32_t *src = malloc(N * 16);
        uint32_t x = 2463534242u;
        for (NSUInteger i = 0; i < N * 4; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; src[i] = x; }
        NSMutableArray<NSData *> *results = [NSMutableArray array];
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        int rc = 0;
        for (id<MTLDevice> dev in MTLCopyAllDevices()) {
            NSError *e = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&e];
            id<MTLFunction> fn = [lib newFunctionWithName:@"k"];
            id<MTLComputePipelineState> ps = fn ? [dev newComputePipelineStateWithFunction:fn error:&e] : nil;
            if (!ps) { printf("%s: pipeline REFUSED: %s\n", dev.name.UTF8String, e.localizedDescription.UTF8String); rc = 1; continue; }
            id<MTLBuffer> in = [dev newBufferWithBytes:src length:N * 16 options:MTLResourceStorageModeShared];
            id<MTLBuffer> out = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
            memset(out.contents, 0xAB, N * 4);
            id<MTLCommandQueue> q = [dev newCommandQueue];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps]; [ce setBuffer:in offset:0 atIndex:0]; [ce setBuffer:out offset:0 atIndex:1];
            [ce dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) { printf("%s: command buffer status %ld\n", dev.name.UTF8String, (long)cb.status); rc = 1; continue; }
            [results addObject:[NSData dataWithBytes:out.contents length:N * 4]];
            [names addObject:dev.name];
            const uint32_t *o = out.contents;
            printf("%s: ran, out[0..3] = %08x %08x %08x %08x\n", dev.name.UTF8String, o[0], o[1], o[2], o[3]);
        }
        if (results.count == 2) {
            const uint32_t *a = results[0].bytes, *b = results[1].bytes; NSUInteger bad = 0, first = NSUIntegerMax;
            for (NSUInteger i = 0; i < N; i++) if (a[i] != b[i]) { bad++; if (first == NSUIntegerMax) first = i; }
            if (bad) printf("MISMATCH: %lu of %lu differ, first at %lu (%08x vs %08x)\n", (unsigned long)bad, (unsigned long)N, (unsigned long)first, a[first], b[first]);
            else printf("SAME: all %lu outputs equal on %s and %s\n", (unsigned long)N, names[0].UTF8String, names[1].UTF8String);
            if (bad) rc = 1;
        } else rc = 1;
        return rc;
    }
}
