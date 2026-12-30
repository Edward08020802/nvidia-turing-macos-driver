// surfharness.m <NVMTLDriver.bundle> [frames] : loads a COPY of the Metal plugin into this process only (nothing installed)
// and replays what WindowServer does with a software-decoded video on the T2000 (2026-12-17):
// a pool of CPU-written IOSurfaces, each frame wrapped in a NEW texture (CoreAnimation's update_surface), sampled by a GPU
// copy, the wrapper let go. Run with NVMTL_NO_SURFACE_SHARE=1 so every surface takes the private-image path that a full
// BAR1 forces on WindowServer.
//   - per frame: CPU time from wrapping the surface to commit (the compositor's share), p50/p95/mean
//   - correctness: every frame's pixels are read back on the GPU and compared with what the CPU wrote (3 frames in flight,
//     a pool of 4 surfaces reused only after their last reader finished, as a correct producer does)
// Build: xcrun clang -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -framework IOKit
//        tools/nvsurfin/surfharness.m -o build/nvsurfin/surfharness && codesign -f -s - build/nvsurfin/surfharness
// Run:   NVMTL_PROCESS_ENV=1 NVMTL_NO_SURFACE_SHARE=1 NVMTL_LOG_PATH=<log> [NVMTL_SURFIN_ASYNC=1 NVMTL_SURF_KEEP_MS=1000] (tools/nvsurfin/test.sh)
//        build/nvsurfin/surfharness <bundle> [frames, 600] [WxH, 1920x1080]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <IOKit/IOKitLib.h>
#include <objc/message.h>
#include <stdatomic.h>

enum { POOL = 4, INFLIGHT = 3, RING = 3 };
static int W = 1920, H = 1080;
static _Atomic int g_bad, g_checked;

static uint32_t frame_value(int i) { return 0xFF000000u | ((uint32_t)(i + 1) * 0x9E3779B1u & 0x00FFFFFFu); }
static int cmp_u64(const void *a, const void *b) { uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b; return x < y ? -1 : x > y; }

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { printf("usage: surfharness <NVMTLDriver.bundle> [frames] [WxH]\n"); return 2; }
        if (argc > 3 && sscanf(argv[3], "%dx%d", &W, &H) != 2) { printf("bad size %s\n", argv[3]); return 2; }
        setvbuf(stdout, NULL, _IONBF, 0);
        const int frames = argc > 2 ? atoi(argv[2]) : 600;
        NSBundle *b = [NSBundle bundleWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSError *e = nil;
        if (![b loadAndReturnError:&e]) { printf("FAIL: cannot load bundle: %s\n", e.description.UTF8String); return 2; }
        Class dc = NSClassFromString(@"NVMTLDevice");
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        if (!dc || !svc) { printf("FAIL: no NVMTLDevice class or NVAccel service\n"); return 2; }
        id<MTLDevice> dev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([dc alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
        if (!dev) { printf("FAIL: device init returned nil\n"); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        printf("device %s, %d frames of %dx%d BGRA from a pool of %d surfaces\n", dev.name.UTF8String, frames, W, H, POOL);
        printf("knobs: SURFIN_ASYNC=%s SURF_KEEP_MS=%s NO_SURFACE_SHARE=%s\n", getenv("NVMTL_SURFIN_ASYNC") ?: "-",
               getenv("NVMTL_SURF_KEEP_MS") ?: "-", getenv("NVMTL_NO_SURFACE_SHARE") ?: "-");

        // SURFH_NV12=1: two-plane 4:2:0 frames ('420v', what a video decoder hands out), each plane wrapped on its own
        // (R8 luma, RG8 chroma), as CoreAnimation's YCbCr path does
        const int nv12 = getenv("SURFH_NV12") && getenv("SURFH_NV12")[0] == '1';
        const size_t y0 = (((size_t)W * H) + 16383) & ~(size_t)16383;
        IOSurfaceRef pool[POOL];
        for (int k = 0; k < POOL; k++) {
            NSDictionary *p = !nv12
                ? @{ (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H), (id)kIOSurfaceBytesPerElement: @4,
                     (id)kIOSurfaceBytesPerRow: @(W * 4), (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') }
                : @{ (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H), (id)kIOSurfacePixelFormat: @((uint32_t)'420v'),
                     (id)kIOSurfaceAllocSize: @(y0 + (size_t)W * H / 2),
                     (id)kIOSurfacePlaneInfo: @[
                        @{ (id)kIOSurfacePlaneWidth: @(W), (id)kIOSurfacePlaneHeight: @(H), (id)kIOSurfacePlaneBytesPerElement: @1,
                           (id)kIOSurfacePlaneBytesPerRow: @(W), (id)kIOSurfacePlaneOffset: @0, (id)kIOSurfacePlaneSize: @((size_t)W * H) },
                        @{ (id)kIOSurfacePlaneWidth: @(W / 2), (id)kIOSurfacePlaneHeight: @(H / 2), (id)kIOSurfacePlaneBytesPerElement: @2,
                           (id)kIOSurfacePlaneBytesPerRow: @(W), (id)kIOSurfacePlaneOffset: @(y0), (id)kIOSurfacePlaneSize: @((size_t)W * H / 2) } ] };
            pool[k] = IOSurfaceCreate((__bridge CFDictionaryRef)p);
            if (!pool[k]) { printf("FAIL: IOSurfaceCreate\n"); return 1; }
        }
        if (nv12) printf("frames are two-plane 4:2:0 ('420v'), chroma plane at offset %zu\n", y0);
        MTLTextureDescriptor *wy = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:W height:H mipmapped:NO];
        MTLTextureDescriptor *wc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:W / 2 height:H / 2 mipmapped:NO];
        wy.usage = wc.usage = MTLTextureUsageShaderRead; wy.storageMode = wc.storageMode = MTLStorageModeShared;
        MTLTextureDescriptor *ty = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:W height:H mipmapped:NO];
        MTLTextureDescriptor *tc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:W / 2 height:H / 2 mipmapped:NO];
        ty.storageMode = tc.storageMode = MTLStorageModePrivate;
        id<MTLTexture> targetY[RING], targetC[RING];
        for (int k = 0; k < RING; k++) { targetY[k] = [dev newTextureWithDescriptor:ty]; targetC[k] = [dev newTextureWithDescriptor:tc]; }
        MTLTextureDescriptor *wd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        wd.usage = MTLTextureUsageShaderRead; wd.storageMode = MTLStorageModeShared;   // what CoreAnimation asks for an image's surface
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target[RING]; id<MTLBuffer> rb[RING];
        for (int k = 0; k < RING; k++) { target[k] = [dev newTextureWithDescriptor:td]; rb[k] = [dev newBufferWithLength:4 * 4 options:MTLResourceStorageModeShared]; }
        dispatch_semaphore_t slots = dispatch_semaphore_create(INFLIGHT);
        uint64_t *enc = calloc((size_t)frames, sizeof *enc);
        const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i = 0; i < frames; i++) @autoreleasepool {
            dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);   // frame i-3 is done, so pool[i % 4] (last read by i-4) is free
            IOSurfaceRef s = pool[i % POOL];
            const uint32_t v = frame_value(i);
            IOSurfaceLock(s, 0, NULL);   // the decoder writes the frame
            if (!nv12) { uint32_t *px = IOSurfaceGetBaseAddress(s); for (size_t n = 0; n < (size_t)W * H; n++) px[n] = v; }
            else {
                memset(IOSurfaceGetBaseAddressOfPlane(s, 0), (int)(v & 0xFF), (size_t)W * H);
                uint16_t *c = IOSurfaceGetBaseAddressOfPlane(s, 1), cv = (uint16_t)(v >> 8);
                for (size_t n = 0; n < (size_t)W * H / 4; n++) c[n] = cv;
            }
            IOSurfaceUnlock(s, 0, NULL);
            const uint64_t a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (nv12) {
                id<MTLTexture> wY = [dev newTextureWithDescriptor:wy iosurface:s plane:0], wC = [dev newTextureWithDescriptor:wc iosurface:s plane:1];
                if (!wY || !wC) { printf("FAIL: frame %d: no plane wrapper\n", i); return 1; }
                const int k = i % RING;
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                [bl copyFromTexture:wY sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                          toTexture:targetY[k] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [bl copyFromTexture:wC sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W / 2, H / 2, 1)
                          toTexture:targetC[k] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [bl copyFromTexture:targetY[k] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(W - 1, H - 1, 0) sourceSize:MTLSizeMake(1, 1, 1)
                           toBuffer:rb[k] destinationOffset:0 destinationBytesPerRow:1 destinationBytesPerImage:1];
                [bl copyFromTexture:targetC[k] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(W / 2 - 1, H / 2 - 1, 0) sourceSize:MTLSizeMake(1, 1, 1)
                           toBuffer:rb[k] destinationOffset:4 destinationBytesPerRow:2 destinationBytesPerImage:2];
                [bl endEncoding];
                id<MTLBuffer> mine = rb[k];
                [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    const uint8_t *g = mine.contents;
                    const int bad = done.status != MTLCommandBufferStatusCompleted || g[0] != (v & 0xFF) || g[4] != ((v >> 8) & 0xFF) || g[5] != ((v >> 16) & 0xFF);
                    if (bad && atomic_fetch_add(&g_bad, 1) < 8)
                        printf("  BAD frame %d: want Y %02x CbCr %02x %02x, got %02x %02x %02x (status %ld)\n", i, v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, g[0], g[4], g[5], (long)done.status);
                    atomic_fetch_add(&g_checked, 1);
                    dispatch_semaphore_signal(slots);
                }];
                [cb commit];
                wY = wC = nil;
                enc[i] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a;
                continue;
            }
            id<MTLTexture> wrap = [dev newTextureWithDescriptor:wd iosurface:s plane:0];   // a new wrapper every frame
            if (!wrap) { printf("FAIL: frame %d: no wrapper\n", i); return 1; }
            const int k = i % RING;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl copyFromTexture:wrap sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                      toTexture:target[k] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            const MTLOrigin probe[4] = { {0, 0, 0}, {W - 1, 0, 0}, {W / 2, H / 2, 0}, {W - 1, H - 1, 0} };
            for (int p = 0; p < 4; p++)
                [bl copyFromTexture:target[k] sourceSlice:0 sourceLevel:0 sourceOrigin:probe[p] sourceSize:MTLSizeMake(1, 1, 1)
                           toBuffer:rb[k] destinationOffset:(NSUInteger)p * 4 destinationBytesPerRow:4 destinationBytesPerImage:4];
            [bl endEncoding];
            id<MTLBuffer> mine = rb[k];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                const uint32_t *got = mine.contents; int bad = done.status != MTLCommandBufferStatusCompleted;
                for (int p = 0; p < 4; p++) if (got[p] != v) bad = 1;
                if (bad && atomic_fetch_add(&g_bad, 1) < 8)
                    printf("  BAD frame %d: want %08x got %08x %08x %08x %08x (status %ld)\n", i, v, got[0], got[1], got[2], got[3], (long)done.status);
                atomic_fetch_add(&g_checked, 1);
                dispatch_semaphore_signal(slots);
            }];
            [cb commit];
            wrap = nil;   // CoreAnimation lets the wrapper go after the frame
            enc[i] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a;
        }
        for (int k = 0; k < INFLIGHT; k++) dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        for (int k = 0; k < INFLIGHT; k++) dispatch_semaphore_signal(slots);   // back to its start value before it is freed
        const double wall = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e9;
        const int warm = frames > 20 ? 10 : 0;
        uint64_t sum = 0; for (int i = warm; i < frames; i++) sum += enc[i];
        qsort(enc + warm, (size_t)(frames - warm), sizeof *enc, cmp_u64);
        const int n = frames - warm;
        printf("compositor share per frame (wrap -> commit): mean %.2f ms, p50 %.2f ms, p95 %.2f ms, max %.2f ms\n",
               sum / 1e6 / n, enc[warm + n / 2] / 1e6, enc[warm + n * 95 / 100] / 1e6, enc[frames - 1] / 1e6);
        printf("wall: %.2f s for %d frames = %.1f fps (incl. the CPU fill of %d MB per frame)\n", wall, frames, frames / wall, W * H * 4 >> 20);
        // teardown under the held-image policy: let everything go, wait past the hold time, wrap once more to expire
        for (int k = 0; k < POOL; k++) { CFRelease(pool[k]); pool[k] = NULL; }
        usleep(1500 * 1000);
        @autoreleasepool {
            NSDictionary *p = @{ (id)kIOSurfaceWidth: @64, (id)kIOSurfaceHeight: @64, (id)kIOSurfaceBytesPerElement: @4,
                                 (id)kIOSurfaceBytesPerRow: @256, (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') };
            IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)p);
            MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
            id<MTLTexture> t = [dev newTextureWithDescriptor:sd iosurface:s plane:0];
            id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1, 1, 1)
                       toBuffer:rb[0] destinationOffset:0 destinationBytesPerRow:4 destinationBytesPerImage:4];
            [bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
            printf("teardown: expiry wrap %s\n", cb.status == MTLCommandBufferStatusCompleted ? "ok" : "FAILED");
            t = nil; CFRelease(s);
        }
        const int bad = atomic_load(&g_bad), checked = atomic_load(&g_checked);
        printf("%s: %d of %d frames read back wrong\n", bad || checked != frames ? "FAIL" : "PASS", bad, checked);
        return bad || checked != frames ? 1 : 0;
    }
}
