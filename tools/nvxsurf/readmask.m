// Bind writable IOSurface textures to a kernel that only writes one of them.
// Test binding before/after the pipeline, swapping slots and replacing an input.
// An unchanged input seed is essential: a spurious writeback can undo a newer frame.
#include "device.h"
#import <IOSurface/IOSurface.h>

static NSString *const shader =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "kernel void copytile(texture2d<float, access::read> src [[texture(0)]],"
     " texture2d<float, access::write> dst [[texture(1)]], uint2 xy [[thread_position_in_grid]]) {"
     " dst.write(src.read(xy),xy); }";

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = open_device(argc > 1 ? argv[1] : NULL);
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:shader options:nil error:&err];
        id<MTLComputePipelineState> ps = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"copytile"] error:&err] : nil;
        if (!ps) { fprintf(stderr, "pipeline: %s\n", err.description.UTF8String); return 2; }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:64 height:64 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModeShared;
        IOSurfaceRef surf[3];
        id<MTLTexture> tex[3];
        for (int i = 0; i < 3; i++) {
            surf[i] = IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @64, (id)kIOSurfaceHeight: @64,
                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') });
            if (!surf[i]) return 2;
            tex[i] = [dev newTextureWithDescriptor:td iosurface:surf[i] plane:0];
            if (!tex[i] || IOSurfaceLock(surf[i], 0, NULL)) return 2;
            memset(IOSurfaceGetBaseAddress(surf[i]), i ? 0x11 : 0x55, IOSurfaceGetAllocSize(surf[i]));
            if (IOSurfaceUnlock(surf[i], 0, NULL)) return 2;
        }
        int bad = 0;
        for (int pass = 0; pass < 4; pass++) {
            int src = pass % 2, dst = 1 - src;
            unsigned seed = IOSurfaceGetSeed(surf[src]), unused = IOSurfaceGetSeed(surf[2]);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            if (!(pass & 2)) [ce setComputePipelineState:ps];
            [ce setTexture:tex[2] atIndex:1];
            [ce setTexture:tex[src] atIndex:0];
            [ce setTexture:tex[dst] atIndex:1];
            if (pass & 2) [ce setComputePipelineState:ps];
            [ce dispatchThreads:MTLSizeMake(32,32,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) return 2;
            unsigned after = IOSurfaceGetSeed(surf[src]), rebound = IOSurfaceGetSeed(surf[2]);
            if (IOSurfaceLock(surf[dst], kIOSurfaceLockReadOnly, NULL)) return 2;
            unsigned wrong = 0;
            for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) {
                uint8_t expected = (dst == 0 || (x < 32 && y < 32)) ? 0x55 : 0x11;
                uint8_t *p = (uint8_t *)IOSurfaceGetBaseAddress(surf[dst]) + y * IOSurfaceGetBytesPerRow(surf[dst]) + 4*x;
                for (int i = 0; i < 4; i++) wrong += p[i] != expected;
            }
            if (IOSurfaceUnlock(surf[dst], kIOSurfaceLockReadOnly, NULL)) return 2;
            printf("pass %d input seed %u -> %u, unused seed %u -> %u, wrong bytes %u\n", pass, seed, after, unused, rebound, wrong);
            bad += seed != after || unused != rebound || wrong;
        }
        for (int i = 0; i < 3; i++) CFRelease(surf[i]);
        return bad ? 1 : 0;
    }
}
