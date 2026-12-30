#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <objc/message.h>

static id<MTLDevice> open_device(const char *bundle) {
    if (bundle && *bundle) {
        NSBundle *b = [NSBundle bundleWithPath:[NSString stringWithUTF8String:bundle]];
        NSError *e = nil;
        if (![b loadAndReturnError:&e]) { fprintf(stderr, "cannot load bundle: %s\n", e.description.UTF8String); return nil; }
        Class dc = NSClassFromString(@"NVMTLDevice");
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
        if (!dc || !svc) return nil;
        return ((id (*)(id, SEL, mach_port_t))objc_msgSend)([dc alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    }
    for (id<MTLDevice> d in MTLCopyAllDevices()) if (!d.isLowPower && [d.name containsString:@"T2000"]) return d;
    return nil;
}
