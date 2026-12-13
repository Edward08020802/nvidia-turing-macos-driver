// gltest: open an OpenGL window, clear it to magenta, report the renderer and what the window shows on screen.
// Proves that a window rendered on one GPU reaches the panel. Exits by itself after ~3 s.
#import <AppKit/AppKit.h>
#import <OpenGL/gl.h>
#include <dlfcn.h>

@interface View : NSOpenGLView
@end
@implementation View
- (void)drawRect:(NSRect)r {
    [[self openGLContext] makeCurrentContext];
    glClearColor(1, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    [[self openGLContext] flushBuffer];
}
@end

typedef CGImageRef (*CaptureFn)(CGRect, uint32_t, uint32_t, uint32_t);

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSOpenGLPixelFormatAttribute a[] = {NSOpenGLPFADoubleBuffer, NSOpenGLPFAAccelerated, NSOpenGLPFAColorSize, 24, 0};
        NSOpenGLPixelFormat *pf = [[NSOpenGLPixelFormat alloc] initWithAttributes:a];
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 320, 200)
                                                  styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        View *v = [[View alloc] initWithFrame:NSMakeRect(0, 0, 320, 200) pixelFormat:pf];
        w.contentView = v;
        w.title = @"gpuprefer test";
        [w makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [v setNeedsDisplay:YES];
            [v display];
            [[v openGLContext] makeCurrentContext];
            printf("GL_RENDERER: %s\n", glGetString(GL_RENDERER));
            // An app may capture its own window without Screen Recording permission.
            CaptureFn cap = (CaptureFn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
            if (cap) {
                CGImageRef img = cap(CGRectNull, 1 << 3 /* IncludingWindow */, (uint32_t)w.windowNumber, 1 /* IgnoreFraming */);
                if (img) {
                    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
                    NSColor *c = [[rep colorAtX:rep.pixelsWide / 2 y:rep.pixelsHigh / 2]
                        colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
                    printf("window centre on screen: r=%.0f g=%.0f b=%.0f (magenta = 255 0 255)\n",
                           c.redComponent * 255, c.greenComponent * 255, c.blueComponent * 255);
                    CGImageRelease(img);
                } else printf("window capture: no image\n");
            } else printf("window capture: CGWindowListCreateImage unavailable\n");
            [NSApp terminate:nil];
        });
        [NSApp run];
    }
    return 0;
}
