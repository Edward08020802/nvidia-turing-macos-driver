// trybundle.dylib (DYLD_INSERT_LIBRARIES): Metal, and so Apple's OpenGL, loads the driver build in TEXBUNDLE=<NVMTLDriver.bundle> instead of the
// installed one, in this process only. tools/nvtess/trydriver.m does this for Metal programs; OpenGL finds its device another way.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
static NSString *swap(NSString *p) {
    const char *b = getenv("TEXBUNDLE");
    if (!b || ![p.stringByStandardizingPath isEqualToString:@"/Library/GPUBundles/NVMTLDriver.bundle"]) return p;
    fprintf(stderr, "trybundle: %s\n", b); return @(b);
}
static id (*o_init)(id, SEL, NSString *), (*o_with)(id, SEL, NSString *);
static id n_init(id s, SEL c, NSString *p) { return o_init(s, c, swap(p)); }
static id n_with(id s, SEL c, NSString *p) { return o_with(s, c, swap(p)); }
__attribute__((constructor)) static void on(void) {
    Method a = class_getInstanceMethod([NSBundle class], @selector(initWithPath:)), b = class_getClassMethod([NSBundle class], @selector(bundleWithPath:));
    o_init = (void *)method_setImplementation(a, (IMP)n_init); o_with = (void *)method_setImplementation(b, (IMP)n_with);
}
