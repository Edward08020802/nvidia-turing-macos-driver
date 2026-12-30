// gpuprefer: make an app render on the NVIDIA GPU (Quadro T2000) on the P15.
//
// The P15's panel is wired to the Intel GPU, so macOS gives apps the Intel GPU unless they ask for the other one:
// OpenGL lists the NVIDIA renderer only as an "offline" renderer, and MTLCreateSystemDefaultDevice returns the Intel
// device. Loaded with DYLD_INSERT_LIBRARIES (Steam launch option, see install.sh), this library:
//   - OpenGL: adds "allow offline renderers" + the NVIDIA renderer ID to every pixel format the app asks for
//     (CGLChoosePixelFormat and -[NSOpenGLPixelFormat initWithAttributes:]); a display mask is dropped because the
//     NVIDIA renderer drives no display. If that pixel format cannot be made, the app's own request is used unchanged.
//   - Metal: MTLCreateSystemDefaultDevice returns the high-performance (non-low-power) device.
// Frames rendered on the NVIDIA GPU reach the Intel-driven panel the way Apple's dual-GPU MacBooks do it: WindowServer
// composites the window's surface. Nothing outside the process is changed.
//
// Environment: GPUPREFER_OFF=1 disables it; GPUPREFER_LOG=0 stops the log (~/Library/Logs/gpuprefer.log);
// GPUPREFER_FRAMELOG=<csv> writes one line per OpenGL buffer swap (frame interval, time blocked in the swap);
// GPUPREFER_GLKERNEL=0 turns off the GL compute bridge and its tessellation support (below); GPUPREFER_PIPELOG=1 logs
// refused pipelines; GPUPREFER_TESSLOG=1 logs the buffers of the first GL tessellation dispatches (debug);
// GPUPREFER_XLATE=<dylib> loads another translator build in this process (testing); GPUPREFER_GLSYNC=0 stops Apple GL's
// frame hand-over from waiting for the GPU (on by default, see glSyncInstall).
// GPUPREFER_GLSYNC=swap | all: older ways to wait for the GPU, see glSyncInstall; GPUPREFER_VSYNC=0 ignores vsync (measuring only).
// GL tessellation needs the translator built 2026-11-20 or later (nvmtl_translate_set_kernel_stage_in_ext); with an
// older translator that part stays off and the bridge behaves as before.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <uuid/uuid.h>
#include <objc/message.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if __has_feature(objc_arc)
#error "build without ARC (manual retain/release for the Create/Copy rules)"
#endif

#define INTERPOSE(replacement, original)                                                                 \
    __attribute__((used)) static struct { const void *r; const void *o; } interpose_##original          \
        __attribute__((section("__DATA,__interpose"))) = {(const void *)(unsigned long)&replacement,      \
                                                          (const void *)(unsigned long)&original};

static int gOff;
static int gLog = 1;
static GLint gRenderer;          // NVIDIA GL renderer ID, 0 = none found
static pthread_once_t gOnce = PTHREAD_ONCE_INIT;

static void logf_(const char *fmt, ...) {
    if (!gLog) return;
    const char *home = getenv("HOME");
    if (!home) return;
    char path[1024];
    snprintf(path, sizeof path, "%s/Library/Logs/gpuprefer.log", home);
    FILE *f = fopen(path, "a");
    if (!f) return;
    time_t t = time(NULL);
    char ts[32];
    strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", localtime(&t));
    fprintf(f, "%s %d %s: ", ts, getpid(), getprogname());
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

// Calls made from this image are not interposed, so these reach the real functions.
static void findNvidiaRenderer(void) {
    CGLRendererInfoObj info = NULL;
    GLint count = 0;
    if (CGLQueryRendererInfo(0xFFFFFFFF, &info, &count) != kCGLNoError || !info) return;
    CGLContextObj saved = CGLGetCurrentContext();
    for (GLint i = 0; i < count && !gRenderer; i++) {
        GLint rid = 0, accel = 0;
        CGLDescribeRenderer(info, i, kCGLRPRendererID, &rid);
        CGLDescribeRenderer(info, i, kCGLRPAccelerated, &accel);
        if (!accel) continue;
        CGLPixelFormatAttribute a[] = {kCGLPFARendererID, (CGLPixelFormatAttribute)rid, kCGLPFAAllowOfflineRenderers,
                                       kCGLPFAAccelerated, (CGLPixelFormatAttribute)0};
        CGLPixelFormatObj pf = NULL;
        GLint n = 0;
        if (CGLChoosePixelFormat(a, &pf, &n) != kCGLNoError || !pf) continue;
        CGLContextObj ctx = NULL;
        if (CGLCreateContext(pf, NULL, &ctx) == kCGLNoError && ctx) {
            CGLSetCurrentContext(ctx);
            const char *vendor = (const char *)glGetString(GL_VENDOR);
            const char *name = (const char *)glGetString(GL_RENDERER);
            if (vendor && strstr(vendor, "NVIDIA")) {
                gRenderer = rid;
                logf_("OpenGL: NVIDIA renderer 0x%08x (%s)", rid, name ? name : "?");
            }
            CGLSetCurrentContext(saved);
            CGLDestroyContext(ctx);
        }
        CGLDestroyPixelFormat(pf);
    }
    CGLSetCurrentContext(saved);
    CGLDestroyRendererInfo(info);
    if (!gRenderer) logf_("OpenGL: no NVIDIA renderer found, apps keep their own choice");
}

static void ensureRenderer(void) { pthread_once(&gOnce, findNvidiaRenderer); }

// Attributes that carry one value after them (CGL and NSOpenGL share the numbers).
static int takesValue(uint32_t a) {
    switch (a) {
        case kCGLPFAAuxBuffers: case kCGLPFAColorSize: case kCGLPFAAlphaSize: case kCGLPFADepthSize:
        case kCGLPFAStencilSize: case kCGLPFAAccumSize: case kCGLPFASampleBuffers: case kCGLPFASamples:
        case kCGLPFARendererID: case kCGLPFADisplayMask: case kCGLPFAOpenGLProfile: case kCGLPFAVirtualScreenCount:
            return 1;
        default:
            return 0;
    }
}

// Copy `in` (0-terminated) into `out` (room for cap entries) without renderer pins, display masks or offline
// switches, then append allow-offline + the NVIDIA renderer. Returns 0 if it does not fit.
static int rewrite(const uint32_t *in, uint32_t *out, size_t cap) {
    size_t o = 0;
    for (size_t i = 0; in[i]; i++) {
        uint32_t a = in[i];
        int v = takesValue(a);
        if (a == kCGLPFARendererID || a == kCGLPFADisplayMask || a == kCGLPFAAllowOfflineRenderers ||
            a == kCGLPFAAllRenderers || a == kCGLPFAFullScreen) {
            if (v) i++;
            continue;
        }
        if (o + 2 > cap) return 0;
        out[o++] = a;
        if (v) out[o++] = in[++i];
    }
    if (o + 4 > cap) return 0;
    out[o++] = kCGLPFAAllowOfflineRenderers;
    out[o++] = kCGLPFARendererID;
    out[o++] = (uint32_t)gRenderer;
    out[o] = 0;
    return 1;
}

static CGLError my_CGLChoosePixelFormat(const CGLPixelFormatAttribute *attribs, CGLPixelFormatObj *pix, GLint *npix) {
    if (gOff || !attribs) return CGLChoosePixelFormat(attribs, pix, npix);
    ensureRenderer();
    uint32_t mod[128];
    if (gRenderer && rewrite((const uint32_t *)attribs, mod, 128)) {
        CGLError e = CGLChoosePixelFormat((const CGLPixelFormatAttribute *)mod, pix, npix);
        if (e == kCGLNoError && pix && *pix) {
            static int once;
            if (!once++) logf_("OpenGL: pixel format on the NVIDIA renderer");
            return e;
        }
        logf_("OpenGL: NVIDIA pixel format refused (%d), using the app's own request", (int)e);
    }
    return CGLChoosePixelFormat(attribs, pix, npix);
}
INTERPOSE(my_CGLChoosePixelFormat, CGLChoosePixelFormat)

// AppKit creates its pixel formats inside the shared cache, where interposing may not reach: swizzle it as well.
static id (*origNSInit)(id, SEL, const NSOpenGLPixelFormatAttribute *);
static id my_NSInit(id self, SEL sel, const NSOpenGLPixelFormatAttribute *attribs) {
    if (gOff || !attribs) return origNSInit(self, sel, attribs);
    ensureRenderer();
    uint32_t mod[128];
    if (gRenderer && rewrite((const uint32_t *)attribs, mod, 128)) {
        // A failed init releases self, so probe with a fresh object first.
        id probe = origNSInit([NSOpenGLPixelFormat alloc], sel, (const NSOpenGLPixelFormatAttribute *)mod);
        if (probe) {
            [self release];
            static int once;
            if (!once++) logf_("OpenGL: NSOpenGLPixelFormat on the NVIDIA renderer");
            return probe;
        }
        logf_("OpenGL: NVIDIA NSOpenGLPixelFormat refused, using the app's own request");
    }
    return origNSInit(self, sel, attribs);
}

static id<MTLDevice> my_MTLCreateSystemDefaultDevice(void) NS_RETURNS_RETAINED;
static id<MTLDevice> my_MTLCreateSystemDefaultDevice(void) {
    if (gOff) return MTLCreateSystemDefaultDevice();
    NSArray<id<MTLDevice>> *all = MTLCopyAllDevices();
    id<MTLDevice> pick = nil;
    for (id<MTLDevice> d in all)
        if (!d.lowPower && !d.removable) { pick = [d retain]; break; }
    [all release];
    if (pick) {
        static int once;
        if (!once++) logf_("Metal: default device -> %s", pick.name.UTF8String);
        return pick;
    }
    return MTLCreateSystemDefaultDevice();
}
INTERPOSE(my_MTLCreateSystemDefaultDevice, MTLCreateSystemDefaultDevice)

// Translator override (opt-in, GPUPREFER_XLATE=<dylib>): nullmoth's Metal plugin dlopens libnvmtl_translate.dylib from
// its bundle; with this set, that one dlopen gets the given build instead, in this process only. For testing a rebuilt
// translator on one game before it goes into the driver bundle (WindowServer loads it too). The plugin names its
// shader cache after the BUNDLED file, so set NVMTL_SPVCACHE_OFF=1 (+ NVMTL_PROCESS_ENV=1) with it, or the test's
// SPIR-V lands under the stock translator's cache tag. Every other dlopen goes through unchanged, with the original
// caller (dlopen_from), so @rpath/@loader_path lookups resolve as before.
static const char *gXlate;
static void *(*gDlopenFrom)(const char *, int, void *);

// Pipeline-failure log (opt-in, GPUPREFER_PIPELOG=1): every render pipeline nullmoth's NVMTLDevice refuses is written
// to gpuprefer.log with its error and functions. Apple's GL only prints "Fallback to SW ... because buildPipelineState
// failed" once and never says why. Installed when the plugin first opens its translator (NVMTLDevice exists by then).
static int gPipeLog;
static id (*origRP2)(id, SEL, MTLRenderPipelineDescriptor *, NSError **);
static id (*origRP4)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, void *, NSError **);
static void pipeFail(const char *how, MTLRenderPipelineDescriptor *d, NSError *e) {
    static int n;
    if (n++ >= 64) return;
    MTLVertexDescriptor *vd = d.vertexDescriptor;
    NSMutableString *attrs = [NSMutableString string];
    for (NSUInteger i = 0; vd && i < 31; i++) {
        MTLVertexAttributeDescriptor *a = vd.attributes[i];
        if (a.format != MTLVertexFormatInvalid)
            [attrs appendFormat:@" a%lu:fmt%lu@%lu/b%lu", (unsigned long)i, (unsigned long)a.format, (unsigned long)a.offset,
                                (unsigned long)a.bufferIndex];
    }
    logf_("PIPELINE REFUSED (%s): %s | vertex %s (%s) fragment %s (%s) | colour0 fmt %lu depth %lu stencil %lu samples %lu |%s",
          how, e ? e.localizedDescription.UTF8String : "(no error)", d.vertexFunction.name.UTF8String ?: "-",
          d.vertexFunction ? object_getClassName(d.vertexFunction) : "-", d.fragmentFunction.name.UTF8String ?: "-",
          d.fragmentFunction ? object_getClassName(d.fragmentFunction) : "-", (unsigned long)d.colorAttachments[0].pixelFormat,
          (unsigned long)d.depthAttachmentPixelFormat, (unsigned long)d.stencilAttachmentPixelFormat,
          (unsigned long)d.rasterSampleCount, attrs.UTF8String);
}
static id my_RP2(id self, SEL sel, MTLRenderPipelineDescriptor *d, NSError **err) {
    NSError *e = nil;
    id r = origRP2(self, sel, d, &e);
    if (!r) pipeFail("descriptor:error:", d, e);
    if (err) *err = e;
    return r;
}
static id my_RP4(id self, SEL sel, MTLRenderPipelineDescriptor *d, MTLPipelineOption o, void *refl, NSError **err) {
    NSError *e = nil;
    id r = origRP4(self, sel, d, o, refl, &e);
    if (!r) pipeFail("descriptor:options:reflection:error:", d, e);
    if (err) *err = e;
    return r;
}
static id (*origCP2)(id, SEL, id, NSError **);
static id my_CP2(id self, SEL sel, id fn, NSError **err) {
    NSError *e = nil;
    id r = origCP2(self, sel, fn, &e);
    static int n;
    if (!r && n++ < 32) {
        SEL bt = sel_registerName("bitcodeType"), pd = sel_registerName("pluginData"), bd = sel_registerName("bitcodeDataInternal");
        long btype = [fn respondsToSelector:bt] ? (long)((unsigned char (*)(id, SEL))objc_msgSend)(fn, bt) : -1;
        id pdata = [fn respondsToSelector:pd] ? ((id (*)(id, SEL))objc_msgSend)(fn, pd) : nil;
        id bdata = [fn respondsToSelector:bd] ? ((id (*)(id, SEL))objc_msgSend)(fn, bd) : nil;
        logf_("COMPUTE REFUSED: %s | function %s class %s type %lu bitcodeType %ld pluginData %lu B bitcode %lu B device %s",
              e ? e.localizedDescription.UTF8String : "(no error)", [fn name].UTF8String ?: "-", object_getClassName(fn),
              (unsigned long)[(id<MTLFunction>)fn functionType], btype,
              [pdata isKindOfClass:[NSData class]] ? (unsigned long)[(NSData *)pdata length] : 0,
              [bdata isKindOfClass:[NSData class]] ? (unsigned long)[(NSData *)bdata length] : 0,
              [[(id<MTLFunction>)fn device] name].UTF8String ?: "-");
        void *bt_[16]; int k = backtrace(bt_, 16); char **s = backtrace_symbols(bt_, k);
        for (int i = 1; s && i < k && i < 10; i++) logf_("    %s", s[i]);
        free(s);
    }
    if (err) *err = e;
    return r;
}
// GL compute bridge (on by default; GPUPREFER_GLKERNEL=0 turns it off). For some draws (Unigine's instanced surfaces) Apple's GL-on-Metal
// builds a COMPUTE pipeline from a GL shader (an _MTLFunctionInternal of type kernel carrying GL IR + pluginData).
// nullmoth 2.9 converts Apple's GL vertex and fragment functions (nvmtl_gl_function) but its compute path refuses this
// one ("this function is not ours"), and GL then does that vertex work on the CPU for the rest of the process. Here the
// GL kernel is converted the way the plugin converts the other stages, with the plugin's OWN internal steps
// (nvmtl_gl_lower: Apple's GLD plugin lowers GL IR + pluginData to AIR; nvmtl_gl_make_function: an NVMTL function of
// that AIR, stage "kernel", with the plugin return data its compute reflection already knows how to publish). They are
// not exported; they are found by name in the plugin's own (local) symbol table, and only in plugin versions whose
// source was checked to have these two signatures (kGLKernelBuilds: 2.9, 3.2, by UUID). Any other build leaves this off.
static int gGLKernel;
typedef NSData *(*gl_lower_fn)(NSData *, NSData *, NSData **, NSString **);
typedef id (*gl_make_fn)(NSData *, NSString *, NSString *, NSData *, NSError **);
static gl_lower_fn gGlLower;
static gl_make_fn gGlMake;
static BOOL (*gIsAppleGL)(id);
static id (*origCD4)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, void *, NSError **);

// NVMTLDriver builds (Mach-O LC_UUID; the bundle's version string is "0.1" in every release) whose plugin source has
// static NSData *nvmtl_gl_lower(NSData *, NSData *, NSData **, NSString **) and
// static id<MTLFunction> nvmtl_gl_make_function(NSData *, NSString *, NSString *, NSData *, NSError **)
static const struct { const char *version, *uuid; } kGLKernelBuilds[] = {
    { "2.9", "A10A5A33-3E56-3809-A3AA-9E22B6E218D8" },
    { "3.2", "F0F48A54-E1A8-38E7-9389-49AFAA38CE0C" },
    // 3.2 + tools/nvmtl32/resset-noclasslist.patch (2026-12-05): only the ResSet class test changed; same two functions
    { "3.2+resset", "63E96304-B413-3237-A3DA-0EDEF56F4279" },
    // that + tools/nvrtd3/plugin-lazy32.patch (2026-12-06, T2000 runtime power-off): macro calls at the top of NVMTLDevice
    // methods and the lazy Vulkan device in nvmtl_vk.c; the two functions above are untouched
    { "3.2+resset+lazy", "20FD2AA7-EF5A-3232-BC19-E52E74DFB2C3" },
    // that + tools/nvsurfin/surfin-ws.patch (2026-12-17, WindowServer surface-in: held private images, no wait for the
    // copy); NVMTLDevice.m surface cache, nvmtl_vk.c write_host, NVMTLTexture dealloc; the two functions above are untouched
    { "3.2+resset+lazy+surfin", "6EB566D9-2A1B-37BF-A2CE-D389ED56B0F2" },
    // Same GL bridge, with simulator-only IOSurface scheduling.
    { "3.2+resset+lazy+surfin+sim", "7535BE47-E1B2-309A-8029-13FB574C013B" },
    // that + tools/nvxsurf/partial.patch (2026-12-21, simulator partial redraws): compute setTexture/dispatch barrier and
    // the schedule policy header only; the two functions above are untouched
    { "3.2+resset+lazy+surfin+sim+partial", "882CE805-F4F2-314E-8A1B-260828A05F0A" },
    // that + tools/nvtex/plugin-texture.patch (2026-12-21, texture fixes): storage views of mip levels, the A8/BGR5A1 formats;
    // the two functions above are untouched
    { "3.2+resset+lazy+surfin+sim+partial+tex", "58361242-6F1B-3756-89B5-948B5918FBB3" },
    // that + tools/nvtess/plugin-stagein.patch (2026-12-22): the plugin delivers the compute stage-in region, index buffer and
    // misaligned offsets itself (glTessInstall steps aside); the two functions above are untouched
    { "3.2+resset+lazy+surfin+sim+partial+tex+stagein", "4973F23A-6D85-333C-A5D6-B51BC51BED0C" },
#ifdef GLK_LOCAL_BUILD   // the build made last by tools/nvplugin/build.sh, which checks that both functions still look like this
    { "3.2+nvplugin", GLK_LOCAL_BUILD },
#endif
};

static const uint8_t *imageUUID(const struct mach_header_64 *mh) {
    const struct load_command *lc = (const struct load_command *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize))
        if (lc->cmd == LC_UUID) return ((const struct uuid_command *)lc)->uuid;
    return NULL;
}

// A non-exported function of a loaded image, by its symbol name (needs the image's local symbols, which nullmoth's
// release plugins keep). Returns NULL when the name is absent or not in __TEXT.
static void *imageLocalSymbol(const struct mach_header_64 *mh, const char *name) {
    const struct load_command *lc = (const struct load_command *)(mh + 1);
    const struct segment_command_64 *text = NULL, *linkedit = NULL; const struct symtab_command *st = NULL;
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
            if (!strcmp(sg->segname, SEG_TEXT)) text = sg;
            else if (!strcmp(sg->segname, SEG_LINKEDIT)) linkedit = sg;
        } else if (lc->cmd == LC_SYMTAB) st = (const struct symtab_command *)lc;
    }
    if (mh->magic != MH_MAGIC_64 || !text || !linkedit || !st) return NULL;
    const intptr_t slide = (intptr_t)mh - (intptr_t)text->vmaddr;
    const char *lbase = (const char *)(slide + linkedit->vmaddr - linkedit->fileoff);
    const struct nlist_64 *sym = (const struct nlist_64 *)(lbase + st->symoff);
    const char *strs = lbase + st->stroff;
    for (uint32_t i = 0; i < st->nsyms; i++) {
        if ((sym[i].n_type & (N_STAB | N_TYPE)) != N_SECT || !sym[i].n_value) continue;
        if (strcmp(strs + sym[i].n_un.n_strx, name)) continue;
        if (sym[i].n_value < text->vmaddr || sym[i].n_value >= text->vmaddr + text->vmsize) return NULL;
        return (void *)(sym[i].n_value + slide);
    }
    return NULL;
}

static int glKernelResolve(void) {
    void *f = dlsym(RTLD_DEFAULT, "nvmtl_gl_function"), *x = dlsym(RTLD_DEFAULT, "nvmtl_externs_of_airs");
    gIsAppleGL = (BOOL (*)(id))dlsym(RTLD_DEFAULT, "nvmtl_gl_is_apple_gl_function");
    Dl_info di;
    if (!f || !x || !gIsAppleGL || !dladdr(f, &di) || !di.dli_fbase) { logf_("GL kernel bridge: plugin symbols not found"); return 0; }
    const struct mach_header_64 *mh = (const struct mach_header_64 *)di.dli_fbase;
    const uint8_t *u = mh->magic == MH_MAGIC_64 ? imageUUID(mh) : NULL;
    char us[37] = "?";
    if (u) uuid_unparse_upper(u, us);
    const char *ver = NULL;
    for (size_t i = 0; i < sizeof kGLKernelBuilds / sizeof *kGLKernelBuilds; i++)
        if (!strcmp(us, kGLKernelBuilds[i].uuid)) ver = kGLKernelBuilds[i].version;
    if (!ver) { logf_("GL kernel bridge: NVMTLDriver build %s was not checked for this bridge - off", us); return 0; }
    gGlLower = (gl_lower_fn)imageLocalSymbol(mh, "_nvmtl_gl_lower");
    gGlMake = (gl_make_fn)imageLocalSymbol(mh, "_nvmtl_gl_make_function");
    if (!gGlLower || !gGlMake) { logf_("GL kernel bridge: NVMTLDriver %s has no nvmtl_gl_lower/make_function symbols - off", ver); return 0; }
    logf_("GL kernel bridge: NVMTLDriver %s, nvmtl_gl_lower +0x%lx, nvmtl_gl_make_function +0x%lx", ver,
          (unsigned long)((uintptr_t)gGlLower - (uintptr_t)mh), (unsigned long)((uintptr_t)gGlMake - (uintptr_t)mh));
    return 1;
}

static id glKernelBridge(id fn) {
    if (!fn || !gGlLower || !gIsAppleGL(fn) || [(id<MTLFunction>)fn functionType] != MTLFunctionTypeKernel) return nil;
    NSData *ir = ((id (*)(id, SEL))objc_msgSend)(fn, sel_registerName("bitcodeDataInternal"));
    id pd = [fn respondsToSelector:sel_registerName("pluginData")] ? ((id (*)(id, SEL))objc_msgSend)(fn, sel_registerName("pluginData")) : nil;
    if (![ir isKindOfClass:[NSData class]] || !ir.length || ![pd isKindOfClass:[NSData class]]) return nil;
    static NSMutableDictionary *cache;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    NSMutableData *key = [NSMutableData dataWithData:ir];
    [key appendData:pd];
    pthread_mutex_lock(&lock);
    if (!cache) cache = [NSMutableDictionary new];
    id hit = [[cache objectForKey:key] retain];
    pthread_mutex_unlock(&lock);
    if (hit) return [hit autorelease];
    NSData *ret = nil; NSString *why = nil; NSError *err = nil;
    NSData *bc = gGlLower([NSData dataWithData:ir], pd, &ret, &why);
    if (!bc) { logf_("GL kernel bridge: lowering failed - %s", why.UTF8String ?: "?"); return nil; }
    id mine = gGlMake(bc, @"__main", @"kernel", ret, &err);
    if (!mine) { logf_("GL kernel bridge: %s", err.localizedDescription.UTF8String ?: "no function"); return nil; }
    static int n;
    if (n++ < 16) logf_("GL kernel bridge: GL kernel (IR %lu B + pluginData %lu B) -> %lu B AIR -> %s", (unsigned long)ir.length,
                        (unsigned long)[pd length], (unsigned long)bc.length, object_getClassName(mine));
    pthread_mutex_lock(&lock);
    if (cache.count >= 1024) [cache removeAllObjects];
    [cache setObject:mine forKey:key];
    pthread_mutex_unlock(&lock);
    return mine;
}

// GL tessellation (part of the bridge). Apple's tessellation-control kernel reads its patch control points through a
// stage-in layout with an INDEXED step function and reads the encoder's stage-in region (first vertex / count). nullmoth
// 2.9 passes neither the index buffer nor the region: its stage-in words carry formats and strides only, and its compute
// encoder has no setStageInRegion: (the forwarding net drops it). So, for Apple GL kernels only:
//  - before the pipeline is built, the translator (our build, nvmtl_translate_set_kernel_stage_in_ext) is told the
//    descriptor's indexType/indexBufferIndex and that the region arrives at buffer index GLTESS_REGION_SLOT;
//  - -[NVMTLComputeCommandEncoder setStageInRegion:] (added here) puts the region there as 6 words with setBytes,
//    the MTLStageInRegionIndirectArguments layout, which the indirect variant binds as it is.
// Slot 30 is the last Metal buffer index; Apple GL's kernels use 0-8 and 19. Any compute encoder in the process gets the
// method, so an app that sets a stage-in region AND binds its own buffer 30 would see it replaced (none known).
#define GLTESS_REGION_SLOT 30
#define GLTESS_REMAINDER_SLOT 29   /* see realignBeforeDispatch */
static int realignInstall(Class c);
static void *gXlateHandle;
static uint32_t (*gStageInExt)(const uint32_t *, uint32_t);
static void my_setStageInRegion(id self, SEL sel, MTLRegion r) {
    uint32_t w[6] = { (uint32_t)r.origin.x, (uint32_t)r.origin.y, (uint32_t)r.origin.z,
                      (uint32_t)r.size.width, (uint32_t)r.size.height, (uint32_t)r.size.depth };
    ((void (*)(id, SEL, const void *, NSUInteger, NSUInteger))objc_msgSend)(self, @selector(setBytes:length:atIndex:), w, sizeof w, GLTESS_REGION_SLOT);
    static int n;
    if (gPipeLog && n++ < 8) logf_("stage-in region (%u,%u,%u) size (%u,%u,%u) -> buffer %d", w[0], w[1], w[2], w[3], w[4], w[5], GLTESS_REGION_SLOT);
}
static void my_setStageInRegionIndirect(id self, SEL sel, id<MTLBuffer> b, NSUInteger off) {
    ((void (*)(id, SEL, id, NSUInteger, NSUInteger))objc_msgSend)(self, @selector(setBuffer:offset:atIndex:), b, off, GLTESS_REGION_SLOT);
    static int n;
    if (gPipeLog && n++ < 8) logf_("stage-in region (indirect, offset %lu) -> buffer %d", (unsigned long)off, GLTESS_REGION_SLOT);
}
static void glTessInstall(void) {
    if (!gXlateHandle) gXlateHandle = dlopen(NULL, RTLD_NOW);
    gStageInExt = (uint32_t (*)(const uint32_t *, uint32_t))dlsym(gXlateHandle, "nvmtl_translate_set_kernel_stage_in_ext");
    if (!gStageInExt) { logf_("GL tessellation: this translator has no nvmtl_translate_set_kernel_stage_in_ext - off"); return; }
    Class c = objc_getClass("NVMTLComputeCommandEncoder");
    if (!c) { gStageInExt = NULL; logf_("GL tessellation: no NVMTLComputeCommandEncoder - off"); return; }
    if (class_getInstanceMethod(c, sel_registerName("nvmtlStageInBind:"))) {
        gStageInExt = NULL;   // this plugin does all of it (tools/nvtess), for every kernel and not only Apple GL's
        logf_("GL tessellation: stage-in is delivered by the driver"); return;
    }
    struct { SEL sel; IMP imp; } m[2] = { { @selector(setStageInRegion:), (IMP)my_setStageInRegion },
                                          { @selector(setStageInRegionWithIndirectBuffer:indirectBufferOffset:), (IMP)my_setStageInRegionIndirect } };
    for (int i = 0; i < 2; i++) {
        struct objc_method_description md = protocol_getMethodDescription(@protocol(MTLComputeCommandEncoder), m[i].sel, YES, YES);
        if (!md.types) { gStageInExt = NULL; logf_("GL tessellation: no protocol signature for %s - off", sel_getName(m[i].sel)); return; }
        if (!class_addMethod(c, m[i].sel, m[i].imp, md.types)) {
            Method have = class_getInstanceMethod(c, m[i].sel);
            if (have) method_setImplementation(have, m[i].imp);
        }
    }
    int rl = realignInstall(c);
    logf_("GL tessellation: stage-in region -> buffer %d, index buffer passed to the translator%s", GLTESS_REGION_SLOT,
          rl ? ", misaligned bindings realigned (remainders at buffer 29)" : "");
}
// The translator's thread-local extras for this Apple GL kernel's pipeline (cleared by the caller after it is built).
// Returns the translator's answer: 0 refused, 1 accepted, 2 accepted INCLUDING the remainder buffer (see below), the
// only case in which this pipeline's misaligned bindings may be moved.
static int glTessExtSet(MTLComputePipelineDescriptor *d) {
    if (!gStageInExt || !gIsAppleGL || !d.computeFunction || !gIsAppleGL(d.computeFunction)) return 0;
    MTLStageInputOutputDescriptor *sd = d.stageInputDescriptor;
    uint32_t w[5] = { 2 | 4, 0, 0, GLTESS_REGION_SLOT, GLTESS_REMAINDER_SLOT };
    for (NSUInteger i = 0; sd && i < 31; i++) {
        MTLStepFunction st = sd.layouts[i].stepFunction;
        if (sd.layouts[i].stride && (st == MTLStepFunctionThreadPositionInGridXIndexed || st == MTLStepFunctionThreadPositionInGridYIndexed)) {
            w[0] |= 1; w[1] = sd.indexType == MTLIndexTypeUInt32 ? 1 : 0; w[2] = (uint32_t)sd.indexBufferIndex;
            break;
        }
    }
    return (int)gStageInExt(w, 5);
}

// Misaligned stage-in bindings. nullmoth 2.9 binds a compute buffer whose offset is not 16-byte aligned (Vulkan's
// storage-buffer offset alignment) to a ZERO dummy (NVMTLObjects.m, -[NVMTLComputeCommandEncoder setBuffer:offset:
// atIndex:]). Apple GL binds interleaved vertex attributes at offsets like 8/24 and the index buffer at firstIndex * 2,
// so its tessellation kernel read zeros: no control points (gltess black, Heaven's tessellated surfaces flat/untextured).
// For pipelines whose translation took the remainder buffer (glTessExtSet returned 2), every binding the encoder holds
// at a misaligned offset is moved down to the 16-byte boundary right before each dispatch, and the bytes it moved go to
// buffer GLTESS_REMAINDER_SLOT as one word per buffer index; the translator adds them back in its stage-in fetches.
// Bindings at aligned offsets cost one associated-object lookup per setBuffer once an encoder has recorded one.
static CFMutableSetRef gRealignPipes;
static pthread_mutex_t gRealignLock = PTHREAD_MUTEX_INITIALIZER;
typedef struct { id buf[31]; NSUInteger off[31]; int realign; } RealignState;
static char gRealignKey;
static void (*rlSetPS)(id, SEL, id);
static void (*rlSetBuf)(id, SEL, id, NSUInteger, NSUInteger);
static void (*rlSetOff)(id, SEL, NSUInteger, NSUInteger);
static void (*rlDispTG)(id, SEL, MTLSize, MTLSize);
static void (*rlDispT)(id, SEL, MTLSize, MTLSize);
static void (*rlDispInd)(id, SEL, id, NSUInteger, MTLSize);
static RealignState *realignState(id enc, int create) {
    NSMutableData *d = objc_getAssociatedObject(enc, &gRealignKey);
    if (!d && create) {
        d = [NSMutableData dataWithLength:sizeof(RealignState)];
        objc_setAssociatedObject(enc, &gRealignKey, d, OBJC_ASSOCIATION_RETAIN);
    }
    return d ? (RealignState *)d.mutableBytes : NULL;
}
static void rl_SetPS(id self, SEL sel, id ps) {
    pthread_mutex_lock(&gRealignLock); int on = ps && gRealignPipes && CFSetContainsValue(gRealignPipes, (const void *)ps); pthread_mutex_unlock(&gRealignLock);
    RealignState *st = realignState(self, on);
    if (st) st->realign = on;
    rlSetPS(self, sel, ps);
}
static void rl_SetBuf(id self, SEL sel, id b, NSUInteger off, NSUInteger i) {
    RealignState *st = realignState(self, (off & 15) != 0);
    if (st && i < 31) { st->buf[i] = b; st->off[i] = off; }
    rlSetBuf(self, sel, b, off, i);
}
static void rl_SetOff(id self, SEL sel, NSUInteger off, NSUInteger i) {
    RealignState *st = realignState(self, 0);
    if (st && i < 31) st->off[i] = off;
    else if (off & 15) { static int said; if (!said++) logf_("GL tessellation: setBufferOffset %lu at %lu without a recorded buffer - left misaligned", (unsigned long)off, (unsigned long)i); }
    rlSetOff(self, sel, off, i);
}
static void realignBeforeDispatch(id self) {
    RealignState *st = realignState(self, 0);
    if (!st || !st->realign) return;
    uint32_t rem[31] = { 0 };
    for (int i = 0; i < 31; i++) {
        if (!st->buf[i] || !(st->off[i] & 15) || i == GLTESS_REMAINDER_SLOT || i == GLTESS_REGION_SLOT) continue;
        rem[i] = (uint32_t)(st->off[i] & 15);
        rlSetBuf(self, @selector(setBuffer:offset:atIndex:), st->buf[i], st->off[i] & ~(NSUInteger)15, (NSUInteger)i);
    }
    ((void (*)(id, SEL, const void *, NSUInteger, NSUInteger))objc_msgSend)(self, @selector(setBytes:length:atIndex:), rem, sizeof rem, GLTESS_REMAINDER_SLOT);
    static int n;
    if (gPipeLog && n++ < 8) {
        NSMutableString *s = [NSMutableString string];
        for (int i = 0; i < 31; i++) if (rem[i]) [s appendFormat:@" b%d-%u", i, rem[i]];
        logf_("GL tessellation: dispatch with bindings moved down:%s", s.length ? s.UTF8String : " none");
    }
}
static void rl_DispTG(id self, SEL sel, MTLSize g, MTLSize t) { realignBeforeDispatch(self); rlDispTG(self, sel, g, t); }
static void rl_DispT(id self, SEL sel, MTLSize g, MTLSize t) { realignBeforeDispatch(self); rlDispT(self, sel, g, t); }
static void rl_DispInd(id self, SEL sel, id b, NSUInteger off, MTLSize t) { realignBeforeDispatch(self); rlDispInd(self, sel, b, off, t); }
static int realignInstall(Class c) {
    struct { SEL sel; IMP imp; void **orig; } m[] = {
        { @selector(setComputePipelineState:), (IMP)rl_SetPS, (void **)&rlSetPS },
        { @selector(setBuffer:offset:atIndex:), (IMP)rl_SetBuf, (void **)&rlSetBuf },
        { @selector(setBufferOffset:atIndex:), (IMP)rl_SetOff, (void **)&rlSetOff },
        { @selector(dispatchThreadgroups:threadsPerThreadgroup:), (IMP)rl_DispTG, (void **)&rlDispTG },
        { @selector(dispatchThreads:threadsPerThreadgroup:), (IMP)rl_DispT, (void **)&rlDispT },
        { @selector(dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup:), (IMP)rl_DispInd, (void **)&rlDispInd },
    };
    for (size_t i = 0; i < sizeof m / sizeof m[0]; i++)
        if (!class_getInstanceMethod(c, m[i].sel)) { logf_("GL tessellation: encoder lacks %s - bindings not realigned", sel_getName(m[i].sel)); return 0; }
    for (size_t i = 0; i < sizeof m / sizeof m[0]; i++)
        *m[i].orig = (void *)method_setImplementation(class_getInstanceMethod(c, m[i].sel), m[i].imp);
    gRealignPipes = CFSetCreateMutable(NULL, 0, NULL);
    return 1;
}

// Tessellation dispatch log (debug, GPUPREFER_TESSLOG=1): for the first dispatches of Apple GL tessellation kernels,
// every buffer bound on the compute encoder (GPU address, offset, length), the grid and the stage-in region words.
static int gTessLog;
static CFMutableSetRef gTessPipes;
static pthread_mutex_t gTessLock = PTHREAD_MUTEX_INITIALIZER;
static char gTessKey, gTessPipeKey;
static void (*origCESetPS)(id, SEL, id);
static void (*origCESetBuf)(id, SEL, id, NSUInteger, NSUInteger);
static void (*origCESetBytes)(id, SEL, const void *, NSUInteger, NSUInteger);
static void (*origCESetOff)(id, SEL, NSUInteger, NSUInteger);
static void (*origCEDispTG)(id, SEL, MTLSize, MTLSize);
static void (*origCEDispT)(id, SEL, MTLSize, MTLSize);
static NSMutableDictionary *tessTable(id enc) {
    NSMutableDictionary *t = objc_getAssociatedObject(enc, &gTessKey);
    if (!t) { t = [NSMutableDictionary dictionary]; objc_setAssociatedObject(enc, &gTessKey, t, OBJC_ASSOCIATION_RETAIN); }
    return t;
}
static void my_CESetPS(id self, SEL sel, id ps) {
    pthread_mutex_lock(&gTessLock); BOOL tess = ps && gTessPipes && CFSetContainsValue(gTessPipes, (const void *)ps); pthread_mutex_unlock(&gTessLock);
    objc_setAssociatedObject(self, &gTessPipeKey, tess ? @1 : nil, OBJC_ASSOCIATION_RETAIN);
    origCESetPS(self, sel, ps);
}
static void my_CESetBuf(id self, SEL sel, id b, NSUInteger off, NSUInteger i) {
    tessTable(self)[@(i)] = b ? @[@([(id<MTLBuffer>)b gpuAddress]), @(off), @([(id<MTLBuffer>)b length]), b] : @[@0, @0, @0];
    origCESetBuf(self, sel, b, off, i);
}
static void my_CESetOff(id self, SEL sel, NSUInteger off, NSUInteger i) {
    NSArray *e = tessTable(self)[@(i)];
    if (e) tessTable(self)[@(i)] = e.count > 3 ? @[e[0], @(off), e[2], e[3]] : @[e[0], @(off), e[2]];
    origCESetOff(self, sel, off, i);
}
static void my_CESetBytes(id self, SEL sel, const void *p, NSUInteger len, NSUInteger i) {
    NSMutableString *w = [NSMutableString stringWithFormat:@"bytes %lu", (unsigned long)len];
    for (NSUInteger k = 0; p && k < len / 4 && k < 8; k++) [w appendFormat:@" %u", ((const uint32_t *)p)[k]];
    tessTable(self)[@(i)] = w;
    origCESetBytes(self, sel, p, len, i);
}
static void tessDispatchLog(id self, const char *how, MTLSize g, MTLSize t) {
    if (!objc_getAssociatedObject(self, &gTessPipeKey)) return;
    static int n;
    if (n++ >= 24) return;
    NSMutableString *s = [NSMutableString string];
    NSDictionary *tb = tessTable(self);
    for (NSNumber *k in [tb.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id e = tb[k];
        if ([e isKindOfClass:[NSArray class]])
            [s appendFormat:@" b%@=0x%llx+%@/%@(end 0x%llx)", k, [e[0] unsignedLongLongValue], e[1], e[2], [e[0] unsignedLongLongValue] + [e[2] unsignedLongLongValue]];
        else [s appendFormat:@" b%@=[%@]", k, e];
    }
    logf_("TESS %s %lux%lux%lu tg %lux%lux%lu |%s", how, (unsigned long)g.width, (unsigned long)g.height, (unsigned long)g.depth,
          (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.depth, s.UTF8String);
    // the first dispatches: once the command buffer is done, the raw stage-in data of the first patch (as the kernel
    // should fetch it) and the control points it wrote, for buffers the CPU can read
    if (n > 3) return;
    NSArray *ib = tb[@19], *ov = tb[@7];
    if (ov.count < 4) ov = tb[@0];   // gltess: CSOutVertexBuffer at 0 (Heaven: 7)
    NSMutableArray *ab = [NSMutableArray array];
    for (int k = 2; k <= 5; k++) [ab addObject:tb[@(k)] ?: @[]];
    id<MTLCommandBuffer> cb = [self respondsToSelector:@selector(commandBuffer)] ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(commandBuffer)) : nil;
    if (!cb || ib.count < 4 || ov.count < 4) { logf_("TESS readback: no command buffer or buffers"); return; }
    int seq = n;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)done;
        const uint8_t *ip = [(id<MTLBuffer>)ib[3] contents], *op = [(id<MTLBuffer>)ov[3] contents];
        logf_("TESS readback #%d: index buffer %s, output buffer %s (storage %lu)", seq, ip ? "mapped" : "PRIVATE", op ? "mapped" : "PRIVATE",
              (unsigned long)[(id<MTLBuffer>)ov[3] storageMode]);
        for (int v = 0; v < 3 && ip; v++) {
            uint16_t idx = ((const uint16_t *)(ip + [ib[1] unsignedLongValue]))[v];
            NSMutableString *line = [NSMutableString stringWithFormat:@"  cp %d index %u:", v, idx];
            for (NSUInteger a = 0; a < ab.count; a++) {
                NSArray *e = ab[a];
                const uint8_t *vp = e.count > 3 ? [(id<MTLBuffer>)e[3] contents] : NULL;
                if (!vp) { [line appendString:@" a? -"]; continue; }
                const uint8_t *q = vp + [e[1] unsignedLongValue] + (size_t)idx * 32;
                if (a == 3) { const float *f = (const float *)q; [line appendFormat:@" b5(f2) %.4g %.4g", f[0], f[1]]; }
                else { const __fp16 *h = (const __fp16 *)q; [line appendFormat:@" b%lu(h4) %.4g %.4g %.4g %.4g", (unsigned long)a + 2, (float)h[0], (float)h[1], (float)h[2], (float)h[3]]; }
            }
            logf_("%s", line.UTF8String);
        }
        int cpStride = tb[@7] ? 96 : 64;   // gltess: 4 x float4 per control point (guess; raw words are printed)
        if (!op) {   // private output: copy it (and the tess-factor buffer at 4) to shared memory first (debug only)
            NSArray *tf = tb[@4];
            dispatch_async(dispatch_get_global_queue(0, 0), ^{
                id<MTLCommandBuffer> c2 = [[done commandQueue] commandBuffer];
                id<MTLBuffer> src = ov[3], dst = [[src device] newBufferWithLength:4096 options:MTLResourceStorageModeShared];
                id<MTLBlitCommandEncoder> bl = [c2 blitCommandEncoder];
                [bl copyFromBuffer:src sourceOffset:[ov[1] unsignedLongValue] toBuffer:dst destinationOffset:0 size:512];
                if (tf.count > 3) [bl copyFromBuffer:tf[3] sourceOffset:[tf[1] unsignedLongValue] toBuffer:dst destinationOffset:2048 size:64];
                [bl endEncoding]; [c2 commit]; [c2 waitUntilCompleted];
                const float *f = (const float *)[dst contents];
                for (int c = 0; c < 8; c++) {
                    NSMutableString *line = [NSMutableString stringWithFormat:@"  #%d copied out cp %d:", seq, c];
                    for (int k = 0; k < 16; k++) [line appendFormat:@"%s%.4g", k % 4 ? " " : " | ", f[c * 16 + k]];
                    logf_("%s", line.UTF8String);
                }
                const uint16_t *h = (const uint16_t *)((const uint8_t *)[dst contents] + 2048);
                NSMutableString *line = [NSMutableString stringWithFormat:@"  #%d tess factors (raw u16):", seq];
                for (int k = 0; k < 16; k++) [line appendFormat:@" %04x", h[k]];
                logf_("%s", line.UTF8String);
            });
        }
        for (int c = 0; c < 6 && op; c++) {
            const float *f = (const float *)(op + [ov[1] unsignedLongValue] + (size_t)c * cpStride);
            NSMutableString *line = [NSMutableString stringWithFormat:@"  out cp %d:", c];
            for (int k = 0; k < cpStride / 4; k++) [line appendFormat:@"%s%.4g", k % 4 ? " " : " | ", f[k]];
            logf_("%s", line.UTF8String);
        }
    }];
}
static void my_CEDispTG(id self, SEL sel, MTLSize g, MTLSize t) { tessDispatchLog(self, "groups", g, t); origCEDispTG(self, sel, g, t); }
static void my_CEDispT(id self, SEL sel, MTLSize g, MTLSize t) { tessDispatchLog(self, "threads", g, t); origCEDispT(self, sel, g, t); }
static void tessLogInstall(void) {
    Class c = objc_getClass("NVMTLComputeCommandEncoder");
    if (!c) return;
    gTessPipes = CFSetCreateMutable(NULL, 0, NULL);
#define SWZ(selx, fn, orig) do { Method m_ = class_getInstanceMethod(c, selx); if (m_) orig = (void *)method_setImplementation(m_, (IMP)fn); } while (0)
    SWZ(@selector(setComputePipelineState:), my_CESetPS, origCESetPS);
    SWZ(@selector(setBuffer:offset:atIndex:), my_CESetBuf, origCESetBuf);
    SWZ(@selector(setBufferOffset:atIndex:), my_CESetOff, origCESetOff);
    SWZ(@selector(setBytes:length:atIndex:), my_CESetBytes, origCESetBytes);
    SWZ(@selector(dispatchThreadgroups:threadsPerThreadgroup:), my_CEDispTG, origCEDispTG);
    SWZ(@selector(dispatchThreads:threadsPerThreadgroup:), my_CEDispT, origCEDispT);
#undef SWZ
    logf_("tessellation dispatch log installed");
}

static id my_CD4(id self, SEL sel, MTLComputePipelineDescriptor *d, MTLPipelineOption o, void *refl, NSError **err) {
    int ext = gGLKernel ? glTessExtSet(d) : 0;   // before the bridge: its first translation already needs the region
    id mine = gGLKernel ? glKernelBridge(d.computeFunction) : nil;
    if (gPipeLog && gIsAppleGL && d.computeFunction && gIsAppleGL(d.computeFunction)) {
        MTLStageInputOutputDescriptor *sd = d.stageInputDescriptor;
        NSMutableString *t = [NSMutableString string];
        for (NSUInteger i = 0; sd && i < 16; i++) {
            MTLAttributeDescriptor *a = sd.attributes[i];
            if (a.format != MTLAttributeFormatInvalid)
                [t appendFormat:@" a%lu:fmt%lu@%lu/b%lu", (unsigned long)i, (unsigned long)a.format, (unsigned long)a.offset, (unsigned long)a.bufferIndex];
        }
        for (NSUInteger i = 0; sd && i < 31; i++) {
            MTLBufferLayoutDescriptor *l = sd.layouts[i];
            if (l.stride) [t appendFormat:@" L%lu:stride%lu step%lu rate%lu", (unsigned long)i, (unsigned long)l.stride, (unsigned long)l.stepFunction, (unsigned long)l.stepRate];
        }
        logf_("GL kernel stage-in: %s%s indexType %lu indexBuffer %lu", sd ? "" : "(none)", t.UTF8String,
              sd ? (unsigned long)sd.indexType : 0, sd ? (unsigned long)sd.indexBufferIndex : 0);
    }
    if (mine) {
        d = [[d copy] autorelease];
        d.computeFunction = mine;
    }
    id r = origCD4(self, sel, d, o, refl, err);
    if (ext) gStageInExt(NULL, 0);
    if (ext == 2 && r && gRealignPipes) { pthread_mutex_lock(&gRealignLock); CFSetAddValue(gRealignPipes, (const void *)r); pthread_mutex_unlock(&gRealignLock); }
    if (ext && r && gTessLog && gTessPipes) { pthread_mutex_lock(&gTessLock); CFSetAddValue(gTessPipes, (const void *)r); pthread_mutex_unlock(&gTessLock); }
    return r;
}

static void pipeLogInstall(void) {
    static int done;
    if ((!gPipeLog && !gGLKernel) || done) return;
    Class c = objc_getClass("NVMTLDevice");
    if (!c) return;
    done = 1;
    if (gGLKernel && glKernelResolve()) {
        Method md = class_getInstanceMethod(c, @selector(newComputePipelineStateWithDescriptor:options:reflection:error:));
        if (md) origCD4 = (id(*)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, void *, NSError **))method_setImplementation(md, (IMP)my_CD4);
        logf_("GL kernel bridge installed (%s)", md ? "descriptor path" : "NO descriptor method");
        if (md) glTessInstall();
        if (md && gTessLog) tessLogInstall();
    }
    if (!gPipeLog) return;
    Method mc = class_getInstanceMethod(c, @selector(newComputePipelineStateWithFunction:error:));
    if (mc) origCP2 = (id(*)(id, SEL, id, NSError **))method_setImplementation(mc, (IMP)my_CP2);
    Method m2 = class_getInstanceMethod(c, @selector(newRenderPipelineStateWithDescriptor:error:));
    Method m4 = class_getInstanceMethod(c, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:));
    if (m2) origRP2 = (id(*)(id, SEL, MTLRenderPipelineDescriptor *, NSError **))method_setImplementation(m2, (IMP)my_RP2);
    if (m4) origRP4 = (id(*)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, void *, NSError **))method_setImplementation(m4, (IMP)my_RP4);
    logf_("pipeline log installed on NVMTLDevice (%s, %s)", m2 ? "2-arg" : "-", m4 ? "4-arg" : "-");
}

// GL swap ordering (on unless GPUPREFER_GLSYNC=0). Apple GL's GLDContextRec::flushContext calls -[MTLCommandBuffer
// commitAndWaitUntilSubmitted] and the window surface's swap follows right after. nullmoth 2.9 waits for the GPU there
// only inside WindowServer ("NVAccel cannot order that swap after an NVK fence", NVMTLObjects.m); in an app it returns
// once the work is submitted and relies on surface busy marks. With the T2000 rendering and the Intel GPU compositing the
// panel, the compositor can take the surface before the frame is finished and show what an older frame left in it
// (2026-11-20: Subnautica's menu water jumping back in time; gone with this, confirmed by the user). That call also waits
// for completion now: about one wait per frame in Subnautica (~4.6 ms blocked in the swap, menu ~47 fps).
//
// 2026-12-22: the game's GL thread no longer stands still for that. Two parts:
// - Apple GL calls the same method in the middle of a frame too, from every glBlitFramebuffer (Half-Life and Portal: ~40 %
//   of the GL thread stood there). A committed buffer is now only remembered (the newest per queue; a queue finishes its
//   buffers in order).
// - AppKit hands a frame over in -[NSCGLSurface flushRect:]: it draws it into a surface of a pool and puts that into the
//   window's image queue (CAImageQueueInsertImage), where the window server takes it. Only that last call has to come after
//   the GPU. It is made on a queue of our own once the remembered buffers are finished, while the game already records the
//   next frame. Before AppKit next touches the image queue (flushRect:, synchronize, setSize:, dealloc) the outstanding
//   frame is waited for, so AppKit always finds the queue as if the call had been made in place, and never more than one
//   frame is outstanding. The picture reaches the screen no later than before.
// A frame that goes with a Core Animation transaction (flags >= 4) is handed over in place. If AppKit's call does not come
// through here (not interposed) or a method is missing, the frame is waited for in -[NSIOAccelSurface frontBuffer], or, without
// that one, at every commit. GPUPREFER_GLSYNC=all: every commit waits, as before; =swap: the hand-over waits in place; =0: none.
enum { SYNC_OFF, SYNC_LATER, SYNC_SWAP, SYNC_ALL };
static int gGLSync;
static _Atomic unsigned long gFramesLater, gFramesWaited, gMidFrame;
static _Atomic int gInsertSeen;   // AppKit's CAImageQueueInsertImage comes through my_insertImage
static __thread int gInFlushRect;
static pthread_mutex_t gPendLock = PTHREAD_MUTEX_INITIALIZER;
enum { PEND_MAX = 8 };
static struct { id queue, cb; } gPend[PEND_MAX];   // cb retained; queue only compared (the buffer keeps it alive)
static BOOL (*origCommitWait)(id, SEL);
static id (*origFrontBuffer)(id, SEL);
static void (*origFlushRect)(id, SEL, CGRect), (*origSetSize)(id, SEL, CGSize), (*origSurfDealloc)(id, SEL), (*origSynchronize)(id, SEL);
static int gNoVsync;   // GPUPREFER_VSYNC=0 (measuring only): frames are handed over without waiting for the display
static dispatch_queue_t gLaterQ;
static dispatch_group_t gLaterG;

static _Atomic uint64_t gDrainNs, gGpuNs;   // for the frame log: waited since the last frame, by the GL thread and by the hand-over queue
static uint64_t nowNs(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }

static void waitDone(id cb) { ((void (*)(id, SEL))objc_msgSend)(cb, @selector(waitUntilCompleted)); }
static void pendAdd(id cb) {
    id queue = ((id (*)(id, SEL))objc_msgSend)(cb, @selector(commandQueue)), old = nil;
    pthread_mutex_lock(&gPendLock);
    int slot = -1;
    for (int i = 0; i < PEND_MAX && slot < 0; i++) if (gPend[i].cb && gPend[i].queue == queue) slot = i;
    for (int i = 0; i < PEND_MAX && slot < 0; i++) if (!gPend[i].cb) slot = i;
    if (slot >= 0) { old = gPend[slot].cb; gPend[slot].queue = queue; gPend[slot].cb = [cb retain]; }
    pthread_mutex_unlock(&gPendLock);
    [old release];
    if (slot < 0) waitDone(cb); else gMidFrame++;
}
static int pendTake(id cb[PEND_MAX]) {
    int n = 0;
    pthread_mutex_lock(&gPendLock);
    for (int i = 0; i < PEND_MAX; i++) if (gPend[i].cb) { cb[n++] = gPend[i].cb; gPend[i].cb = gPend[i].queue = nil; }
    pthread_mutex_unlock(&gPendLock);
    return n;
}
static void pendWait(void) {
    id cb[PEND_MAX]; int n = pendTake(cb);
    for (int i = 0; i < n; i++) { waitDone(cb[i]); [cb[i] release]; }
    if (n && ++gFramesWaited == 1) logf_("GL swap sync: first frame waited for in place");
}
static BOOL my_commitWait(id self, SEL sel) {
    BOOL ok = origCommitWait(self, sel);
    if (gGLSync != SYNC_ALL) { pendAdd(self); return ok; }
    waitDone(self);
    return ok && ((MTLCommandBufferStatus (*)(id, SEL))objc_msgSend)(self, @selector(status)) != MTLCommandBufferStatusError;
}
static id my_frontBuffer(id self, SEL sel) {
    id r = origFrontBuffer(self, sel);
    if (gGLSync == SYNC_SWAP || !gInFlushRect || !gInsertSeen) pendWait();
    return r;
}

// The outstanding frame, if there is one, is in its image queue when this returns.
static void laterDrain(void) {
    if (!gLaterG) return;
    uint64_t t = nowNs();
    dispatch_group_wait(gLaterG, DISPATCH_TIME_FOREVER);
    gDrainNs += nowNs() - t;
}

typedef void (*ReleaseFn)(uint32_t type, uint64_t image, void *info);
extern bool CAImageQueueInsertImage(CFTypeRef queue, double t, uint32_t type, uint64_t image, uint32_t flags, ReleaseFn release, void *info);
// A hand-over the image queue refused (it was full, or its window is gone): AppKit's release call for it is made at the next
// flushRect: of any surface, on that thread and under AppKit's lock, as AppKit's own release calls are.
static struct { ReleaseFn fn; uint32_t type; uint64_t image; void *info; } gRefused[PEND_MAX];
static int gNRefused;   // under gPendLock

static void my_synchronize(id self, SEL sel) { laterDrain(); if (!gNoVsync) origSynchronize(self, sel); }
static void hookSynchronize(void) {   // at the first frame: after the plugin's own replacement (NVMTLGLVBlank.m), so this one runs first
    Class c = objc_getClass("NSCGLSurface");
    Method m = c ? class_getInstanceMethod(c, sel_registerName("synchronize")) : NULL;
    if (!m) { gGLSync = SYNC_SWAP; logf_("GL swap sync: AppKit's synchronize not found, frames are waited for in place"); return; }
    origSynchronize = (void (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)my_synchronize);
    if (gNoVsync) logf_("vsync off (GPUPREFER_VSYNC=0)");
}

static bool my_insertImage(CFTypeRef queue, double t, uint32_t type, uint64_t image, uint32_t flags, ReleaseFn release, void *info) {
    if (!gInFlushRect || !origCommitWait) return CAImageQueueInsertImage(queue, t, type, image, flags, release, info);
    static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, hookSynchronize);
    gInsertSeen = 1;
    if (gGLSync != SYNC_LATER || flags >= 4) { pendWait(); return CAImageQueueInsertImage(queue, t, type, image, flags, release, info); }
    id cbs[PEND_MAX]; int n = pendTake(cbs);
    if (!n) return CAImageQueueInsertImage(queue, t, type, image, flags, release, info);   // nothing of ours in it (Intel GPU)
    id *cb = malloc(sizeof cbs); memcpy(cb, cbs, sizeof cbs);
    CFRetain(queue);
    dispatch_group_async(gLaterG, gLaterQ, ^{
        uint64_t t0 = nowNs();
        for (int i = 0; i < n; i++) { waitDone(cb[i]); [cb[i] release]; }
        gGpuNs += nowNs() - t0;
        free(cb);
        if (!CAImageQueueInsertImage(queue, t, type, image, flags, release, info)) {
            pthread_mutex_lock(&gPendLock);
            if (gNRefused < PEND_MAX) { gRefused[gNRefused].fn = release; gRefused[gNRefused].type = type; gRefused[gNRefused].image = image; gRefused[gNRefused++].info = info; }
            pthread_mutex_unlock(&gPendLock);
            static int said; if (said++ < 4) logf_("GL swap sync: the window's image queue refused a frame");
        }
        CFRelease(queue);
        unsigned long k = ++gFramesLater;
        if (k == 1 || k == 1000 || k == 10000) logf_("GL swap sync: %lu frames handed over when the GPU was done, %lu waited for in place, %lu commits", k, (unsigned long)gFramesWaited, (unsigned long)gMidFrame);
    });
    // AppKit's release call for a refused frame, now that its lock is held
    if (gNRefused) {
        typeof(gRefused[0]) r[PEND_MAX]; pthread_mutex_lock(&gPendLock); int k = gNRefused; memcpy(r, gRefused, sizeof r); gNRefused = 0; pthread_mutex_unlock(&gPendLock);
        for (int i = 0; i < k; i++) if (r[i].fn) r[i].fn(r[i].type, r[i].image, r[i].info);
    }
    return true;
}
INTERPOSE(my_insertImage, CAImageQueueInsertImage)

static void my_flushRect(id self, SEL sel, CGRect r) {
    laterDrain();
    gInFlushRect++;
    origFlushRect(self, sel, r);
    gInFlushRect--;
}
static void my_setSize(id self, SEL sel, CGSize z) { laterDrain(); origSetSize(self, sel, z); }
static void my_surfDealloc(id self, SEL sel) { laterDrain(); origSurfDealloc(self, sel); }

static void glSyncInstall(void) {
    static int done;
    if (!gGLSync || done) return;
    Class c = objc_getClass("NVMTLCommandBuffer"), as = objc_getClass("NSIOAccelSurface"), cs = objc_getClass("NSCGLSurface");
    Method m = c ? class_getInstanceMethod(c, @selector(commitAndWaitUntilSubmitted)) : NULL;
    if (!m) return;
    done = 1;
    Method f = as ? class_getInstanceMethod(as, sel_registerName("frontBuffer")) : NULL;
    char t[8] = ""; if (f) method_getReturnType(f, t, sizeof t);
    if (!f || t[0] != '@' || method_getNumberOfArguments(f) != 2) gGLSync = SYNC_ALL;
    if (gGLSync == SYNC_LATER || gGLSync == SYNC_SWAP) {
        Method fr = cs ? class_getInstanceMethod(cs, sel_registerName("flushRect:")) : NULL, sz = cs ? class_getInstanceMethod(cs, @selector(setSize:)) : NULL;
        Method de = cs ? class_getInstanceMethod(cs, @selector(dealloc)) : NULL;
        const char *fe = fr ? method_getTypeEncoding(fr) : "", *se = sz ? method_getTypeEncoding(sz) : "";
        if (strstr(fe, "@0:8{CGRect=") && strstr(se, "@0:8{CGSize=") && de) {
            gLaterG = dispatch_group_create();
            gLaterQ = dispatch_queue_create("gpuprefer.handover", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
            origSetSize = (void (*)(id, SEL, CGSize))method_getImplementation(sz);
            origSurfDealloc = (void (*)(id, SEL))method_getImplementation(de);
            origFlushRect = (void (*)(id, SEL, CGRect))method_getImplementation(fr);
            method_setImplementation(sz, (IMP)my_setSize); method_setImplementation(de, (IMP)my_surfDealloc); method_setImplementation(fr, (IMP)my_flushRect);
        } else gGLSync = SYNC_SWAP;
        origFrontBuffer = (id (*)(id, SEL))method_getImplementation(f);
        method_setImplementation(f, (IMP)my_frontBuffer);
    }
    origCommitWait = (BOOL (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)my_commitWait);
    logf_("GL swap sync on: %s (GPUPREFER_GLSYNC=0 turns it off, =swap waits in place, =all at every commit)",
          gGLSync == SYNC_LATER ? "a frame is handed over when the GPU is done, the game goes on" :
          gGLSync == SYNC_SWAP ? "the frame hand-over waits for the GPU" : "commitAndWaitUntilSubmitted waits for the GPU");
}

static void *my_dlopen(const char *path, int mode) {
    void *caller = __builtin_return_address(0);
    int translator = 0;
    if (path) {
        static const char suffix[] = "/libnvmtl_translate.dylib";
        size_t n = strlen(path), m = sizeof suffix - 1;
        translator = n >= m && !strcmp(path + n - m, suffix);
        if (translator && gXlate && strcmp(path, gXlate) != 0) {
            logf_("translator: %s -> %s", path, gXlate);
            path = gXlate;
        }
    }
    void *h = gDlopenFrom ? gDlopenFrom(path, mode, caller) : dlopen(path, mode);
    if (translator && h) gXlateHandle = h;
    if (translator) { pipeLogInstall(); glSyncInstall(); }
    return h;
}
INTERPOSE(my_dlopen, dlopen)

// Frame-time log (opt-in, GPUPREFER_FRAMELOG=<csv path>): one line per OpenGL buffer swap with the time since the
// previous swap and the time the swap call itself blocked. Covers -[NSOpenGLContext flushBuffer] (swizzled) and
// CGLFlushDrawable (interposed); a flushBuffer that calls CGLFlushDrawable inside is counted once.
static FILE *gFrameLog;                 // opened at the first frame: tools the game starts (sh, sw_vers) must not empty it
static const char *gFrameLogPath;
static pthread_mutex_t gFrameLock = PTHREAD_MUTEX_INITIALIZER;
static __thread int gInFlush;
static uint64_t gPrevFlush;
static unsigned long gFrames;

static void frameNote(uint64_t t0, uint64_t t1) {
    pthread_mutex_lock(&gFrameLock);
    if (!gFrameLog) {
        gFrameLog = fopen(gFrameLogPath, "w");
        if (!gFrameLog) { logf_("frame log: cannot open %s", gFrameLogPath); gFrameLogPath = NULL; pthread_mutex_unlock(&gFrameLock); return; }
        setvbuf(gFrameLog, NULL, _IOFBF, 1 << 16);
        fprintf(gFrameLog, "frame,t_ms,interval_ms,swap_ms,drain_ms,gpu_ms\n");
    }
    if (gPrevFlush)
        fprintf(gFrameLog, "%lu,%.3f,%.3f,%.3f,%.3f,%.3f\n", gFrames, (double)t0 / 1e6, (double)(t0 - gPrevFlush) / 1e6,
                (double)(t1 - t0) / 1e6, (double)atomic_exchange(&gDrainNs, 0) / 1e6, (double)atomic_exchange(&gGpuNs, 0) / 1e6);
    gPrevFlush = t0;
    if (++gFrames % 120 == 0) fflush(gFrameLog);
    pthread_mutex_unlock(&gFrameLock);
}

static CGLError my_CGLFlushDrawable(CGLContextObj ctx) {
    if (!gFrameLogPath || gInFlush) return CGLFlushDrawable(ctx);
    gInFlush = 1;
    uint64_t t0 = nowNs();
    CGLError e = CGLFlushDrawable(ctx);
    frameNote(t0, nowNs());
    gInFlush = 0;
    return e;
}
INTERPOSE(my_CGLFlushDrawable, CGLFlushDrawable)

static void (*origFlushBuffer)(id, SEL);
static void my_flushBuffer(id self, SEL sel) {
    if (!gFrameLogPath || gInFlush) { origFlushBuffer(self, sel); return; }
    gInFlush = 1;
    uint64_t t0 = nowNs();
    origFlushBuffer(self, sel);
    frameNote(t0, nowNs());
    gInFlush = 0;
}

static void frameLogExit(void) {
    if (!gFrameLog) return;
    pthread_mutex_lock(&gFrameLock);
    fflush(gFrameLog);
    pthread_mutex_unlock(&gFrameLock);
}

static void frameLogInit(void) {
    const char *p = getenv("GPUPREFER_FRAMELOG");
    if (!p || !*p) return;
    gFrameLogPath = p;
    Class cls = objc_getClass("NSOpenGLContext");
    Method m = cls ? class_getInstanceMethod(cls, @selector(flushBuffer)) : NULL;
    if (m) origFlushBuffer = (void (*)(id, SEL))method_setImplementation(m, (IMP)my_flushBuffer);
    atexit(frameLogExit);
    logf_("frame log -> %s (flushBuffer %s)", p, m ? "hooked" : "not found");
}

__attribute__((constructor)) static void gpuprefer_init(void) {
    const char *off = getenv("GPUPREFER_OFF");
    gOff = off && *off && strcmp(off, "0") != 0;
    const char *lg = getenv("GPUPREFER_LOG");
    gLog = !(lg && strcmp(lg, "0") == 0);
    // DYLD_INSERT_LIBRARIES stays set: a game whose launcher starts the real game process keeps the preference.
    if (gOff) { logf_("loaded, disabled by GPUPREFER_OFF"); return; }
    Class cls = objc_getClass("NSOpenGLPixelFormat"); // no message: do not run +initialize before main()
    Method m = cls ? class_getInstanceMethod(cls, @selector(initWithAttributes:)) : NULL;
    if (m) origNSInit = (id(*)(id, SEL, const NSOpenGLPixelFormatAttribute *))method_setImplementation(m, (IMP)my_NSInit);
    frameLogInit();
    gDlopenFrom = (void *(*)(const char *, int, void *))dlsym(RTLD_DEFAULT, "dlopen_from");
    const char *pl = getenv("GPUPREFER_PIPELOG");
    gPipeLog = pl && *pl && strcmp(pl, "0") != 0;
    const char *tl = getenv("GPUPREFER_TESSLOG");
    gTessLog = tl && *tl && strcmp(tl, "0") != 0;
    const char *gs = getenv("GPUPREFER_GLSYNC");
    gGLSync = !gs || !*gs ? SYNC_LATER : !strcmp(gs, "0") ? SYNC_OFF : !strcmp(gs, "all") ? SYNC_ALL : !strcmp(gs, "swap") ? SYNC_SWAP : SYNC_LATER;
    const char *vs = getenv("GPUPREFER_VSYNC");
    gNoVsync = vs && strcmp(vs, "0") == 0;
    const char *gk = getenv("GPUPREFER_GLKERNEL");
    gGLKernel = !(gk && strcmp(gk, "0") == 0);   // on unless GPUPREFER_GLKERNEL=0 (it also stays off on any other plugin build)
    const char *xl = getenv("GPUPREFER_XLATE");
    if (xl && *xl) {
        if (access(xl, R_OK) == 0) { gXlate = xl; logf_("translator override: %s", xl); }
        else logf_("translator override %s is not readable; ignored", xl);
    }
    logf_("loaded");
}
