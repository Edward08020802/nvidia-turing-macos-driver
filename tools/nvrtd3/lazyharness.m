// Loads a copy of a patched NVMTLDriver.bundle into THIS process only (nothing installed) and checks the nvrtd3 lazy
// device: capability answers must not make the Vulkan device; the first real use must make it and work.
// Passed 2026-11-27 on the everyday boot: info queries left it deferred (4 RM bridges instead of 8), first use made it
// and a 64 KB GPU fill read back correctly.
// Build: clang -fobjc-arc -framework Foundation -framework Metal -framework IOKit tools/nvrtd3/lazyharness.m -o build/nvrtd3/lazyharness
// Run:   NVMTL_PROCESS_ENV=1 NVMTL_LAZY_DEVICE=1 NVMTL_LOG_PATH=<log file> build/nvrtd3/lazyharness <copy of NVMTLDriver.bundle>
//        (a release plugin ignores NVMTL_* variables unless NVMTL_PROCESS_ENV=1; with nvrtd3=1 on the boot line the
//        lazy device is on without them). During the 8 s hold the process holds GPU info only: count its bridges with
//        ioreg -w0 -l -c IOAccelNVRMBridge -r -d 1 | grep -c "pid <pid>,"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <objc/message.h>

static int logHas(NSString *log, NSString *needle) {
    NSString *s = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:nil];
    return s && [s rangeOfString:needle].location != NSNotFound;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { printf("usage: lazyharness <bundle>\n"); return 2; }
        NSString *log = [NSString stringWithUTF8String:getenv("NVMTL_LOG_PATH") ?: "/tmp/nvmtl.log"];
        NSBundle *b = [NSBundle bundleWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSError *e = nil;
        if (![b loadAndReturnError:&e]) { printf("FAIL: cannot load bundle: %s\n", e.description.UTF8String); return 2; }
        Class cls = NSClassFromString(@"NVMTLDevice");
        if (!cls) { printf("FAIL: no NVMTLDevice class\n"); return 2; }
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        if (!svc) { printf("FAIL: no NVAccel service\n"); return 2; }
        id<MTLDevice> dev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([cls alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
        if (!dev) { printf("FAIL: device init returned nil (see %s)\n", log.UTF8String); return 1; }
        printf("pid %d device: %s\n", getpid(), dev.name.UTF8String);
        printf("  maxBufferLength %lu MB, workingSet %llu MB, Mac2 family %d, maxThreads %lu, barycentrics %d, raytracing %d\n",
               (unsigned long)(dev.maxBufferLength >> 20), dev.recommendedMaxWorkingSetSize >> 20,
               [dev supportsFamily:MTLGPUFamilyMac2], (unsigned long)dev.maxThreadsPerThreadgroup.width,
               dev.supportsShaderBarycentricCoordinates, dev.supportsRaytracing);
        sleep(1);
        const int deferred = logHas(log, @"Vulkan device deferred"), madeEarly = logHas(log, @"making the Vulkan device");
        printf("after capability queries: deferred=%d device-made=%d  -> %s\n", deferred, madeEarly,
               deferred && !madeEarly ? "PASS (no device yet)" : "FAIL");
        printf("holding with GPU info only for 8 s...\n"); fflush(stdout);
        sleep(8);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLBuffer> buf = [dev newBufferWithLength:65536 options:MTLResourceStorageModeShared];
        if (!q || !buf) { printf("FAIL: queue %p buffer %p\n", q, buf); return 1; }
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        [bl fillBuffer:buf range:NSMakeRange(0, 65536) value:0x5A];
        [bl endEncoding];
        [cb commit]; [cb waitUntilCompleted];
        const uint8_t *p = buf.contents; int ok = 1;
        for (int i = 0; i < 65536; i++) if (p[i] != 0x5A) { ok = 0; break; }
        printf("first use: device-made=%d, GPU fill %s (status %ld)\n", logHas(log, @"making the Vulkan device"),
               ok ? "PASS" : "FAIL", (long)cb.status);
        return ok ? 0 : 1;
    }
}
