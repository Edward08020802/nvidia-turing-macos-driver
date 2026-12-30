// trydriver.dylib (DYLD_INSERT_LIBRARIES): a program sees only the NVIDIA GPU, driven by the build in TEXBUNDLE=<NVMTLDriver.bundle>
// instead of the installed one. For trying a driver build in one process, a game included; nothing is installed.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <objc/message.h>
static id<MTLDevice> gDev;
static id<MTLDevice> dev(void) {
    static dispatch_once_t once; dispatch_once(&once, ^{
        const char *b = getenv("TEXBUNDLE"); NSError *e = nil; NSBundle *u = b ? [NSBundle bundleWithPath:@(b)] : nil;
        if (![u loadAndReturnError:&e]) { fprintf(stderr, "trydriver: %s\n", e.description.UTF8String ?: "TEXBUNDLE not set"); return; }
        io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        gDev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), s);
        fprintf(stderr, "trydriver: %s from %s\n", gDev.name.UTF8String ?: "no device", b); });
    return gDev; }
static NSArray<id<MTLDevice>> *my_all(void) NS_RETURNS_RETAINED; static NSArray<id<MTLDevice>> *my_all(void) { return dev() ? @[gDev] : MTLCopyAllDevices(); }
static id<MTLDevice> my_def(void) NS_RETURNS_RETAINED; static id<MTLDevice> my_def(void) { return dev() ?: MTLCreateSystemDefaultDevice(); }
#define INTERPOSE(r, o) __attribute__((used, section("__DATA,__interpose"))) static const void *ip_##o[2] = { (const void *)r, (const void *)o };
INTERPOSE(my_all, MTLCopyAllDevices)
INTERPOSE(my_def, MTLCreateSystemDefaultDevice)
