// rsharness.m <NVMTLDriver.bundle> : loads a COPY of the Metal plugin into this process only (nothing installed) and
// checks the ResSet argument guard the way Messages hits it: as a Mac Catalyst process with StickerKit loaded, where
// objc_getClassList (stock 3.2 guard) faults at 0xbad4007 in swift_getSingletonMetadata.
//   1. guard unit checks on -[NVMTLResSet addObject:]: live object, class object, KVO subclass instance accepted;
//      junk heap blocks refused (not added, no fault)
//   2. a real render pass on the T2000: renderCommandEncoderWithDescriptor (Messages' crash site) + a bound buffer,
//      clear colour read back through a blit
// Build (Catalyst): xcrun clang -target x86_64-apple-ios17.0-macabi -fobjc-arc -framework Foundation -framework Metal
//        -framework IOKit tools/nvmtl32/rsharness.m -o build/nvmtl32/rsharness-macabi && codesign -f -s - <that>
// Run:   NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH=<log> build/nvmtl32/rsharness-macabi build/nvmtl32/patched/NVMTLDriver.bundle
// Expected: the stock bundle dies in step 1 (SIGSEGV, same stack as the Messages reports); the patched one prints PASS.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>

@interface RSObs : NSObject
@property int v;
@end
@implementation RSObs
@end

static int fails;
static void check(int ok, const char *what) { printf("  %-58s %s\n", what, ok ? "ok" : "FAIL"); if (!ok) fails++; }

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { printf("usage: rsharness <NVMTLDriver.bundle>\n"); return 2; }
        setvbuf(stdout, NULL, _IONBF, 0);
        const char *ui = "/System/iOSSupport/System/Library/Frameworks/UIKit.framework/UIKit";
        const char *sk = "/System/Library/Frameworks/StickerKit.framework/StickerKit";
        printf("UIKit %s, StickerKit %s\n", dlopen(ui, RTLD_NOW) ? "loaded" : "NOT loaded", dlopen(sk, RTLD_NOW) ? "loaded" : "NOT loaded");
        NSBundle *b = [NSBundle bundleWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSError *e = nil;
        if (![b loadAndReturnError:&e]) { printf("FAIL: cannot load bundle: %s\n", e.description.UTF8String); return 2; }
        Dl_info di; Class rs = NSClassFromString(@"NVMTLResSet");
        if (!rs) { printf("FAIL: no NVMTLResSet class\n"); return 2; }
        dladdr((__bridge void *)rs, &di);
        printf("plugin %s\n", di.dli_fname);

        printf("1. ResSet guard (stock 3.2 faults here in a Catalyst process with StickerKit):\n");
        id set = [rs new];
        NSUInteger (*cnt)(id, SEL) = (NSUInteger (*)(id, SEL))objc_msgSend;
        void (*add)(id, SEL, void *) = (void (*)(id, SEL, void *))objc_msgSend;
        NSObject *live = [NSObject new];
        add(set, @selector(addObject:), (__bridge void *)live);
        check(cnt(set, @selector(count)) == 1, "live NSObject accepted");
        add(set, @selector(addObject:), (__bridge void *)[NSString class]);
        check(cnt(set, @selector(count)) == 2, "class object (metaclass isa) accepted");
        RSObs *o = [RSObs new];
        [o addObserver:live forKeyPath:@"v" options:0 context:NULL];
        printf("    KVO class: %s\n", object_getClassName(o));
        add(set, @selector(addObject:), (__bridge void *)o);
        check(cnt(set, @selector(count)) == 3, "KVO dynamic subclass instance accepted");
        uintptr_t *junk = malloc(64); memset(junk, 0x41, 64);
        add(set, @selector(addObject:), junk);
        check(cnt(set, @selector(count)) == 3, "heap block with junk isa (unmapped) refused");
        uintptr_t *zero = calloc(8, 8), *toZero = calloc(8, 8); toZero[0] = (uintptr_t)zero;
        add(set, @selector(addObject:), toZero);
        check(cnt(set, @selector(count)) == 3, "heap block whose isa points at zeros refused");
        uintptr_t *selfref = calloc(8, 8), *toSelf = calloc(8, 8); selfref[0] = (uintptr_t)selfref; toSelf[0] = (uintptr_t)selfref;
        add(set, @selector(addObject:), toSelf);
        check(cnt(set, @selector(count)) == 3, "self-referencing fake metaclass without root class refused");
        [o removeObserver:live forKeyPath:@"v"];

        printf("2. render pass on the GPU (Messages' crash site):\n");
        Class dc = NSClassFromString(@"NVMTLDevice");
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        if (!dc || !svc) { printf("FAIL: no NVMTLDevice class or NVAccel service\n"); return 2; }
        id<MTLDevice> dev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([dc alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
        if (!dev) { printf("FAIL: device init returned nil\n"); return 1; }
        printf("    device: %s\n", dev.name.UTF8String);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> vb = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        id<MTLBuffer> rb = [dev newBufferWithLength:64 * 64 * 4 options:MTLResourceStorageModeShared];
        memset(rb.contents, 0, rb.length);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 1, 0, 1);
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        check(re != nil, "renderCommandEncoderWithDescriptor");
        [re setVertexBuffer:vb offset:0 atIndex:0];
        [re endEncoding];
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        [bl copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1)
                   toBuffer:rb destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256 * 64];
        [bl endEncoding];
        [cb commit]; [cb waitUntilCompleted];
        check(cb.status == MTLCommandBufferStatusCompleted, "command buffer completed");
        const uint32_t px = ((const uint32_t *)rb.contents)[64 * 32 + 32];
        printf("    pixel 0x%08x (BGRA green = 0xff00ff00)\n", px);
        check(px == 0xff00ff00, "clear colour read back");
        printf("%s (%d failure%s)\n", fails ? "FAIL" : "PASS", fails, fails == 1 ? "" : "s");
        return fails ? 1 : 0;
    }
}
