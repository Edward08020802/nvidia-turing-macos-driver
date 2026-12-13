// sbxharness <bundle> <profile> [KEY VALUE]...: lazyharness, but a browser's own sandbox profile (extract-profiles.py) is
// applied after the bundle is loaded and before the device is made, as in Chromium/Firefox. Run it through run.sh, which
// counts the process's RM bridges: 4 while holding GPU info = lazy device, 8 = device made.
// Passed 2026-11-29 (everyday boot, build/nvrtd3 plugin 8218f7bb, stand-in node `sudo mknod /dev/nvrtd3 c 255 0`, removed
// after): Chromium GPU, Firefox GPU and Firefox RDD profiles -> no node 8/8, node 4 then 8, GPU fill PASS; unsandboxed
// (kern.bootargs readable, no nvrtd3=1) 8/8 with or without the node.
// Build: clang -fobjc-arc -framework Foundation -framework Metal -framework IOKit sbxharness.m -o <dir>/sbxharness
// (run.sh expects the binary next to itself; copy both to a scratch dir). Profile parameters used: see HANDOFF 2026-11-29.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <objc/message.h>
int sandbox_init_with_parameters(const char *profile, uint64_t flags, const char *const parameters[], char **errorbuf);
int main(int argc, char **argv) {
    @autoreleasepool {
        NSBundle *b = [NSBundle bundleWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSError *e = nil;
        if (![b loadAndReturnError:&e]) { printf("FAIL: cannot load bundle\n"); return 2; }
        Class cls = NSClassFromString(@"NVMTLDevice");
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        if (!cls || !svc) { printf("FAIL: class %p svc %u\n", cls, svc); return 2; }
        FILE *f = fopen(argv[2], "r"); static char prof[65536]; size_t n = fread(prof, 1, sizeof prof - 1, f); prof[n] = 0; fclose(f);
        const char *params[64]; int k = 0; for (int i = 3; i + 1 < argc && k < 62; i += 2) { params[k++] = argv[i]; params[k++] = argv[i+1]; } params[k] = NULL;
        char *err = NULL;
        if (sandbox_init_with_parameters(prof, 0, params, &err) != 0) { printf("sandbox_init FAILED: %s\n", err ?: "?"); return 2; }
        FILE *h = fopen([NSHomeDirectory() stringByAppendingPathComponent:@"NvidiaTuringDriver/README.md"].UTF8String, "r");
        printf("pid %d: %s applied (home file %s)\n", getpid(), argv[2], h ? "READABLE - sandbox not effective" : "blocked - sandbox on");
        id<MTLDevice> dev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([cls alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
        if (!dev) { printf("FAIL: device init returned nil\n"); return 1; }
        printf("  device: %s, maxBufferLength %lu MB, Mac2 %d\n", dev.name.UTF8String, (unsigned long)(dev.maxBufferLength >> 20), [dev supportsFamily:MTLGPUFamilyMac2]);
        printf("  HOLD\n"); fflush(stdout);
        sleep(6);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLBuffer> buf = [dev newBufferWithLength:65536 options:MTLResourceStorageModeShared];
        if (!q || !buf) { printf("FAIL: queue %p buffer %p\n", q, buf); return 1; }
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        [bl fillBuffer:buf range:NSMakeRange(0, 65536) value:0x5A];
        [bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
        const uint8_t *p = buf.contents; int ok = 1;
        for (int i = 0; i < 65536; i++) if (p[i] != 0x5A) { ok = 0; break; }
        printf("  first use: GPU fill %s (status %ld)\n", ok ? "PASS" : "FAIL", (long)cb.status); fflush(stdout);
        printf("  AFTER\n"); fflush(stdout); sleep(2);
        return ok ? 0 : 1;
    }
}
