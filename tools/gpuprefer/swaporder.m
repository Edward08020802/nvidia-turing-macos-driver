// swaporder: do OpenGL frames reach the screen finished and in order? (GPUPREFER_GLSYNC, gpuprefer.m)
// Every frame is cleared to blue, drawn over by slow full-window passes (so the GPU finishes it milliseconds after the CPU
// has handed it over) and last painted in one colour that encodes the frame number (red, green: 16 steps each, blue 0).
// A second thread captures the window as the window server shows it. Wrong: blue left (unfinished), more than one number in
// a picture (torn), or a number lower than one already seen (an older frame came back).
//   swaporder [seconds=6] [passes=6] [vsync=0] [churn=0]   churn: 1 = resize the window while drawing, 2 = take the GL view off and on, 3 = both
//      exit 0 = no wrong picture, 1 = some, 2 = could not test
#import <AppKit/AppKit.h>
#import <OpenGL/gl.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
typedef CGImageRef (*CaptureFn)(CGRect, uint32_t, uint32_t, uint32_t);
static _Atomic unsigned gFrame; static _Atomic int gStop; static _Atomic unsigned gDetach; static uint32_t gWin; static int gShots, gBlue, gTorn, gOld, gNew; static double gSecs = 6;
static double now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9; }
static void *capture(void *x) {
    CaptureFn cap = (CaptureFn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage"); int last = -1;
    while (cap && !gStop) @autoreleasepool {
        CGImageRef im = cap(CGRectNull, 1 << 3, gWin, 1 | 8 | 16); if (!im) continue;
        CFDataRef d = CGDataProviderCopyData(CGImageGetDataProvider(im)); const uint8_t *p = CFDataGetBytePtr(d);
        size_t w = CGImageGetWidth(im), h = CGImageGetHeight(im), bpr = CGImageGetBytesPerRow(im); int first = -1, blue = 0, torn = 0;
        for (int j = 1; j < 16; j++) for (int i = 1; i < 16; i++) {
            const uint8_t *q = p + bpr * (size_t)(h * 0.2 + h * 0.7 * j / 16) + 4 * (size_t)(w * i / 16.0);   // BGRA; the title bar is left out
            if (q[0] > 90) { blue++; continue; }
            int n = ((q[1] + 8) / 17) * 16 + (q[2] + 8) / 17; if (first < 0) first = n; else if (n != first) torn++;
        }
        gShots++; if (blue) gBlue++; if (torn) gTorn++;
        if (first >= 0 && !blue && !torn) { int df = last < 0 ? 1 : (first - last) & 255; if (df > 128) { gOld++; printf("  older: picture shows %d after %d; drawing frame %u (&255 = %u), last detach at %u\n", first, last, gFrame, gFrame & 255, gDetach); } else if (df) gNew++; if (last < 0 || df <= 128) last = first; }
        CFRelease(d); CGImageRelease(im);
    }
    return NULL;
}
static GLuint prog(const char *fs) {
    GLuint p = glCreateProgram(), s = glCreateShader(GL_FRAGMENT_SHADER); glShaderSource(s, 1, &fs, NULL); glCompileShader(s); glAttachShader(p, s); glLinkProgram(p); return p; }
static void quad(void) { glBegin(GL_QUADS); glVertex2f(-1, -1); glVertex2f(1, -1); glVertex2f(1, 1); glVertex2f(-1, 1); glEnd(); }
int main(int c, char **v) { @autoreleasepool {
    if (c > 1) gSecs = atof(v[1]); int passes = c > 2 ? atoi(v[2]) : 6; GLint vs = c > 3 ? atoi(v[3]) : 0; int churn = c > 4 ? atoi(v[4]) : 0;
    [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSOpenGLPixelFormatAttribute a[] = {NSOpenGLPFADoubleBuffer, NSOpenGLPFAAccelerated, NSOpenGLPFAColorSize, 24, 0};
    NSOpenGLPixelFormat *pf = [[NSOpenGLPixelFormat alloc] initWithAttributes:a];
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(60, 60, 1280, 720) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    NSOpenGLView *view = [[NSOpenGLView alloc] initWithFrame:NSMakeRect(0, 0, 1280, 720) pixelFormat:pf];
    w.contentView = view; w.title = @"swaporder"; [w makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES]; gWin = (uint32_t)w.windowNumber;
    [NSApp finishLaunching];
    NSOpenGLContext *g = view.openGLContext; [g makeCurrentContext]; [g setValues:&vs forParameter:NSOpenGLContextParameterSwapInterval];
    printf("renderer %s\n", glGetString(GL_RENDERER));
    GLuint slow = prog("void main(){ vec2 z=gl_FragCoord.xy*0.001; for(int i=0;i<160;i++) z=vec2(z.x*z.x-z.y*z.y,2.0*z.x*z.y)*0.7+vec2(0.31,0.17); gl_FragColor=vec4(0.0,0.0,0.9+0.1*fract(z.x),1.0); }");
    pthread_t t; double t0 = 0, cpu = 0, mx = 0; unsigned n = 0;
    for (;;) @autoreleasepool {
        NSEvent *e; while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES])) [NSApp sendEvent:e];
        double b = now(); if (n == 30) { t0 = b; pthread_create(&t, NULL, capture, NULL); }
        if ((churn & 1) && n > 30 && n % 7 == 0) { [w setContentSize:NSMakeSize(1280 - (n / 7 % 5) * 60, 720 - (n / 7 % 5) * 30)]; [g update]; }
        if ((churn & 2) && n > 30 && n % 50 == 0) { gDetach = n; [g clearDrawable]; [g setView:view]; }
        glViewport(0, 0, (GLsizei)view.bounds.size.width, (GLsizei)view.bounds.size.height);
        glClearColor(0, 0, 1, 1); glClear(GL_COLOR_BUFFER_BIT); glUseProgram(slow); for (int i = 0; i < passes; i++) quad();
        glUseProgram(0); glColor3f((n & 15) / 15.0, ((n >> 4) & 15) / 15.0, 0); quad();
        [g flushBuffer]; gFrame = ++n; double d = now() - b; if (n > 60) { cpu += d; if (d > mx) mx = d; }
        if (t0 && now() - t0 > gSecs) break;
    }
    gStop = 1; pthread_join(t, NULL);
    printf("%.0f fps, longest frame %.1f ms, GL error 0x%x | %d pictures, %d new frames seen | unfinished %d, torn %d, older frame %d\n", (n - 30) / (now() - t0), mx * 1000, glGetError(), gShots, gNew, gBlue, gTorn, gOld);
    if (gShots < 20 || gNew < 10) { puts("NOT TESTED: too few pictures"); return 2; }
    int bad = gBlue + gTorn + gOld; puts(bad ? "WRONG" : "ok"); return bad ? 1 : 0;
} }
