// Can a Vulkan app draw into a macOS window straight through nullmoth's NVK driver (no Metal translation in the app)?
// That is what Wine + DXVK would need to use the T2000 the way Proton does on Linux.
// Lists the instance/device extensions that matter, opens a window with a CAMetalLayer, makes a VK_EXT_metal_surface +
// swapchain on the NVIDIA device, clears each frame to a cycling colour and presents it for a few seconds, then
// prints the frame rate for FIFO (vsync) and, if offered, IMMEDIATE. No Vulkan SDK needed (structs declared here).
// Build: clang -O1 -fobjc-arc -framework Cocoa -framework QuartzCore -framework Metal tools/nullmoth/vkpresent.m -o build/nullmoth/vkpresent
// Run:   VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json build/nullmoth/vkpresent [seconds per mode, default 4]
#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <mach/mach_time.h>

typedef void *H; typedef uint64_t NH;
typedef struct { char name[256]; uint32_t spec; } ExtProps;
typedef struct { uint32_t sType; const void *pNext; const char *name; uint32_t appVer; const char *engine; uint32_t engVer; uint32_t api; } AppInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; const AppInfo *app; uint32_t nLayers; const char *const *layers; uint32_t nExt; const char *const *ext; } InstInfo;
typedef struct { uint32_t flags, count, tsBits, gran[3]; } QFam;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, family, count; const float *prio; } QInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, nQ; const QInfo *q; uint32_t nLayers; const char *const *layers; uint32_t nExt; const char *const *ext; const void *features; } DevInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; const void *layer; } MetalSurfInfo;
typedef struct { uint32_t minImg, maxImg, curW, curH, minW, minH, maxW, maxH, maxLayers, transforms, curTransform, alpha, usage; } SurfCaps;
typedef struct { uint32_t format, colorSpace; } SurfFmt;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; NH surface; uint32_t minImg, format, colorSpace, w, h, layers, usage, sharing, nFam; const uint32_t *fams;
                 uint32_t transform, alpha, presentMode, clipped; NH old; } SwapInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t nWait; const NH *wait; uint32_t nSc; const NH *sc; const uint32_t *idx; int *results; } PresentInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; } SimpleInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, family; } PoolInfo;
typedef struct { uint32_t sType; const void *pNext; NH pool; uint32_t level, count; } CbAlloc;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; const void *inh; } CbBegin;
typedef struct { uint32_t aspect, baseMip, nMip, baseLayer, nLayer; } Range;
typedef struct { uint32_t sType; const void *pNext; uint32_t srcAccess, dstAccess, oldLayout, newLayout, srcQ, dstQ; NH image; Range range; } ImgBarrier;
typedef struct { uint32_t sType; const void *pNext; uint32_t nWait; const NH *wait; const uint32_t *stages; uint32_t nCb; const H *cbs; uint32_t nSig; const NH *sig; } Submit;

static void *lib;
#define F(ret, name, ...) static ret (*name)(__VA_ARGS__);
#define L(name) name = dlsym(lib, #name); if (!name) { printf("missing %s\n", #name); return 2; }
F(int, vkEnumerateInstanceExtensionProperties, const char *, uint32_t *, ExtProps *)
F(int, vkCreateInstance, const InstInfo *, const void *, H *)
F(void *, vkGetInstanceProcAddr, H, const char *)
F(int, vkEnumeratePhysicalDevices, H, uint32_t *, H *)
F(void, vkGetPhysicalDeviceProperties, H, void *)
F(void, vkGetPhysicalDeviceQueueFamilyProperties, H, uint32_t *, QFam *)
F(int, vkEnumerateDeviceExtensionProperties, H, const char *, uint32_t *, ExtProps *)
F(int, vkCreateDevice, H, const DevInfo *, const void *, H *)
F(void, vkGetDeviceQueue, H, uint32_t, uint32_t, H *)
F(int, vkCreateSemaphore, H, const SimpleInfo *, const void *, NH *)
F(int, vkCreateFence, H, const SimpleInfo *, const void *, NH *)
F(int, vkWaitForFences, H, uint32_t, const NH *, uint32_t, uint64_t)
F(int, vkResetFences, H, uint32_t, const NH *)
F(int, vkCreateCommandPool, H, const PoolInfo *, const void *, NH *)
F(int, vkAllocateCommandBuffers, H, const CbAlloc *, H *)
F(int, vkResetCommandBuffer, H, uint32_t)
F(int, vkBeginCommandBuffer, H, const CbBegin *)
F(int, vkEndCommandBuffer, H)
F(void, vkCmdPipelineBarrier, H, uint32_t, uint32_t, uint32_t, uint32_t, const void *, uint32_t, const void *, uint32_t, const ImgBarrier *)
F(void, vkCmdClearColorImage, H, NH, uint32_t, const float *, uint32_t, const Range *)
F(int, vkQueueSubmit, H, uint32_t, const Submit *, NH)
F(int, vkDeviceWaitIdle, H)
F(int, vkGetPhysicalDeviceSurfaceSupportKHR, H, uint32_t, NH, uint32_t *)
F(int, vkGetPhysicalDeviceSurfaceCapabilitiesKHR, H, NH, SurfCaps *)
F(int, vkGetPhysicalDeviceSurfaceFormatsKHR, H, NH, uint32_t *, SurfFmt *)
F(int, vkGetPhysicalDeviceSurfacePresentModesKHR, H, NH, uint32_t *, uint32_t *)
F(int, vkCreateSwapchainKHR, H, const SwapInfo *, const void *, NH *)
F(void, vkDestroySwapchainKHR, H, NH, const void *)
F(int, vkGetSwapchainImagesKHR, H, NH, uint32_t *, NH *)
F(int, vkAcquireNextImageKHR, H, NH, uint64_t, NH, NH, uint32_t *)
F(int, vkQueuePresentKHR, H, const PresentInfo *)

static int has(ExtProps *e, uint32_t n, const char *name) { for (uint32_t i = 0; i < n; i++) if (!strcmp(e[i].name, name)) return 1; return 0; }
static void pump(void) { NSEvent *ev; while ((ev = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES])) [NSApp sendEvent:ev]; }
static double now(void) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9; }

int main(int argc, char **argv) { @autoreleasepool {
    double secs = argc > 1 ? atof(argv[1]) : 4;
    lib = dlopen("/Library/GPUBundles/nvmtl/libvulkan.1.dylib", RTLD_NOW); if (!lib) { printf("cannot load loader: %s\n", dlerror()); return 2; }
    L(vkEnumerateInstanceExtensionProperties) L(vkCreateInstance) L(vkGetInstanceProcAddr) L(vkEnumeratePhysicalDevices) L(vkGetPhysicalDeviceProperties)
    L(vkGetPhysicalDeviceQueueFamilyProperties) L(vkEnumerateDeviceExtensionProperties) L(vkCreateDevice) L(vkGetDeviceQueue) L(vkCreateSemaphore) L(vkCreateFence)
    L(vkWaitForFences) L(vkResetFences) L(vkCreateCommandPool) L(vkAllocateCommandBuffers) L(vkResetCommandBuffer) L(vkBeginCommandBuffer) L(vkEndCommandBuffer)
    L(vkCmdPipelineBarrier) L(vkCmdClearColorImage) L(vkQueueSubmit) L(vkDeviceWaitIdle) L(vkGetPhysicalDeviceSurfaceSupportKHR) L(vkGetPhysicalDeviceSurfaceCapabilitiesKHR)
    L(vkGetPhysicalDeviceSurfaceFormatsKHR) L(vkGetPhysicalDeviceSurfacePresentModesKHR) L(vkCreateSwapchainKHR) L(vkDestroySwapchainKHR) L(vkGetSwapchainImagesKHR)
    L(vkAcquireNextImageKHR) L(vkQueuePresentKHR)

    uint32_t ni = 256; ExtProps ie[256]; vkEnumerateInstanceExtensionProperties(0, &ni, ie);
    printf("instance extensions (%u):", ni); for (uint32_t i = 0; i < ni; i++) printf(" %s", ie[i].name); printf("\n");
    if (!has(ie, ni, "VK_KHR_surface") || !has(ie, ni, "VK_EXT_metal_surface")) { printf("RESULT: no VK_KHR_surface + VK_EXT_metal_surface -> cannot draw into a macOS window\n"); return 1; }
    const char *iext[3] = { "VK_KHR_surface", "VK_EXT_metal_surface", "VK_KHR_portability_enumeration" };
    uint32_t nie = has(ie, ni, iext[2]) ? 3 : 2;
    AppInfo app = { 0, 0, "vkpresent", 1, "none", 1, (1u << 22) | (3u << 12) };
    InstInfo ii = { 1, 0, nie == 3 ? 1 : 0, &app, 0, 0, nie, iext };
    H inst = 0; int r = vkCreateInstance(&ii, 0, &inst); if (r) { printf("vkCreateInstance failed %d\n", r); return 1; }
    int (*vkCreateMetalSurfaceEXT)(H, const MetalSurfInfo *, const void *, NH *) = vkGetInstanceProcAddr(inst, "vkCreateMetalSurfaceEXT");
    if (!vkCreateMetalSurfaceEXT) { printf("RESULT: vkCreateMetalSurfaceEXT not available\n"); return 1; }

    uint32_t npd = 8; H pds[8]; vkEnumeratePhysicalDevices(inst, &npd, pds); H pd = 0; char pname[256] = "";
    for (uint32_t i = 0; i < npd; i++) { uint8_t p[4096]; vkGetPhysicalDeviceProperties(pds[i], p); if (*(uint32_t *)(p + 8) == 0x10de) { pd = pds[i]; strlcpy(pname, (char *)p + 20, sizeof pname); } }
    if (!pd) { printf("no NVIDIA Vulkan device\n"); return 1; }
    printf("device: %s\n", pname);
    uint32_t nd = 512; ExtProps *de = calloc(512, sizeof *de); vkEnumerateDeviceExtensionProperties(pd, 0, &nd, de);
    printf("device has VK_KHR_swapchain: %s, VK_KHR_portability_subset: %s (%u device extensions)\n", has(de, nd, "VK_KHR_swapchain") ? "yes" : "NO", has(de, nd, "VK_KHR_portability_subset") ? "yes" : "no", nd);
    if (getenv("VKPRESENT_LISTDEV")) { for (uint32_t i = 0; i < nd; i++) printf("devext %s\n", de[i].name); }
    if (!has(de, nd, "VK_KHR_swapchain")) { printf("RESULT: no swapchain support\n"); return 1; }

    [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 960, 540) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    win.title = @"vkpresent (NVK direct)"; win.releasedWhenClosed = NO;
    CAMetalLayer *layer = [CAMetalLayer layer]; win.contentView.wantsLayer = YES; win.contentView.layer = layer;
    layer.contentsScale = win.backingScaleFactor; layer.drawableSize = CGSizeMake(960 * win.backingScaleFactor, 540 * win.backingScaleFactor);
    [win makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES]; pump();
    printf("layer device: %s\n", layer.device ? layer.device.name.UTF8String : "(none yet)");

    MetalSurfInfo msi = { 1000217000, 0, 0, (__bridge void *)layer }; NH surf = 0;
    if ((r = vkCreateMetalSurfaceEXT(inst, &msi, 0, &surf))) { printf("RESULT: vkCreateMetalSurfaceEXT failed %d\n", r); return 1; }
    uint32_t nq = 16; QFam qf[16]; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qf); int fam = -1;
    for (uint32_t q = 0; q < nq; q++) { uint32_t ok = 0; vkGetPhysicalDeviceSurfaceSupportKHR(pd, q, surf, &ok); if (ok && (qf[q].flags & 1) && fam < 0) fam = (int)q; }
    if (fam < 0) { printf("RESULT: no graphics queue can present to the surface\n"); return 1; }
    SurfCaps caps; vkGetPhysicalDeviceSurfaceCapabilitiesKHR(pd, surf, &caps);
    uint32_t nf = 32; SurfFmt fm[32]; vkGetPhysicalDeviceSurfaceFormatsKHR(pd, surf, &nf, fm);
    uint32_t nm = 8, pm[8]; vkGetPhysicalDeviceSurfacePresentModesKHR(pd, surf, &nm, pm);
    printf("surface: %ux%u, images %u..%u, usage 0x%x, %u formats (first %u), present modes:", caps.curW, caps.curH, caps.minImg, caps.maxImg, caps.usage, nf, nf ? fm[0].format : 0);
    for (uint32_t i = 0; i < nm; i++) printf(" %u", pm[i]); printf("  (0 immediate, 1 mailbox, 2 fifo)\n");

    const char *dext[2] = { "VK_KHR_swapchain", "VK_KHR_portability_subset" }; uint32_t nde = has(de, nd, dext[1]) ? 2 : 1;
    float prio = 1; QInfo qi = { 2, 0, 0, (uint32_t)fam, 1, &prio }; DevInfo di = { 3, 0, 0, 1, &qi, 0, 0, nde, dext, 0 };
    H dev = 0; if ((r = vkCreateDevice(pd, &di, 0, &dev))) { printf("vkCreateDevice failed %d\n", r); return 1; }
    H queue = 0; vkGetDeviceQueue(dev, (uint32_t)fam, 0, &queue);
    PoolInfo pi = { 39, 0, 2, (uint32_t)fam }; NH pool; vkCreateCommandPool(dev, &pi, 0, &pool);   // RESET_COMMAND_BUFFER
    H cbs[3]; CbAlloc ca = { 40, 0, pool, 0, 3 }; vkAllocateCommandBuffers(dev, &ca, cbs);
    NH acq[3], done[3], fence[3]; SimpleInfo si = { 9, 0, 0 }, fi = { 8, 0, 1 };
    for (int i = 0; i < 3; i++) { vkCreateSemaphore(dev, &si, 0, &acq[i]); vkCreateSemaphore(dev, &si, 0, &done[i]); vkCreateFence(dev, &fi, 0, &fence[i]); }

    uint32_t modes[2] = { 2, 0 }; int bad = 0;
    for (int m = 0; m < 2; m++) {
        int offered = 0; for (uint32_t i = 0; i < nm; i++) if (pm[i] == modes[m]) offered = 1;
        if (!offered) { printf("%s: not offered\n", m ? "IMMEDIATE" : "FIFO"); continue; }
        uint32_t w = caps.curW != 0xFFFFFFFF ? caps.curW : 1920, h = caps.curH != 0xFFFFFFFF ? caps.curH : 1080;
        SwapInfo sw = { 1000001000, 0, 0, surf, caps.minImg < 3 && (caps.maxImg == 0 || caps.maxImg >= 3) ? 3 : caps.minImg, fm[0].format, fm[0].colorSpace, w, h, 1,
                        0x2 | 0x10, 0, 0, 0, 1, (caps.alpha & 1) ? 1 : caps.alpha & -caps.alpha, modes[m], 1, 0 };
        NH sc = 0; if ((r = vkCreateSwapchainKHR(dev, &sw, 0, &sc))) { printf("RESULT: vkCreateSwapchainKHR failed %d\n", r); bad = 1; break; }
        uint32_t nimg = 8; NH imgs[8]; vkGetSwapchainImagesKHR(dev, sc, &nimg, imgs);
        double t0 = now(), worst = 0, last = t0; int frames = 0, errs = 0;
        while (now() - t0 < secs && win.visible) {
            int f = frames % 3; vkWaitForFences(dev, 1, &fence[f], 1, UINT64_MAX); vkResetFences(dev, 1, &fence[f]);
            uint32_t idx; r = vkAcquireNextImageKHR(dev, sc, 2000000000ull, acq[f], 0, &idx);
            if (r < 0 || r == 2) { printf("acquire returned %d at frame %d\n", r, frames); errs++; break; }   // 2 = VK_TIMEOUT
            H cb = cbs[f]; vkResetCommandBuffer(cb, 0); CbBegin bg = { 42, 0, 1, 0 }; vkBeginCommandBuffer(cb, &bg);
            Range rg = { 1, 0, 1, 0, 1 };
            ImgBarrier b1 = { 45, 0, 0, 0x1000, 0, 7, ~0u, ~0u, imgs[idx], rg };
            vkCmdPipelineBarrier(cb, 1, 0x1000, 0, 0, 0, 0, 0, 1, &b1);
            double ph = (now() - t0) * 2; float col[4] = { 0.5f + 0.5f * sin(ph), 0.5f + 0.5f * sin(ph + 2.1), 0.5f + 0.5f * sin(ph + 4.2), 1 };
            vkCmdClearColorImage(cb, imgs[idx], 7, col, 1, &rg);
            ImgBarrier b2 = { 45, 0, 0x1000, 0, 7, 1000001002, ~0u, ~0u, imgs[idx], rg };
            vkCmdPipelineBarrier(cb, 0x1000, 0x2000, 0, 0, 0, 0, 0, 1, &b2);
            vkEndCommandBuffer(cb);
            uint32_t stage = 0x1000; Submit sb = { 4, 0, 1, &acq[f], &stage, 1, &cb, 1, &done[f] };
            if ((r = vkQueueSubmit(queue, 1, &sb, fence[f]))) { printf("submit failed %d\n", r); errs++; break; }
            PresentInfo pinfo = { 1000001001, 0, 1, &done[f], 1, &sc, &idx, 0 };
            r = vkQueuePresentKHR(queue, &pinfo); if (r < 0) { printf("present failed %d at frame %d\n", r, frames); errs++; break; }
            frames++; double t = now(); if (t - last > worst && frames > 3) worst = t - last; last = t; pump();
        }
        double el = now() - t0; vkDeviceWaitIdle(dev);
        printf("%s: %d frames in %.1f s = %.0f fps, worst frame gap %.1f ms, %s\n", m ? "IMMEDIATE" : "FIFO", frames, el, frames / el, worst * 1000, errs ? "ERRORS" : "no errors");
        if (errs || frames < 10) bad = 1;
        vkDestroySwapchainKHR(dev, sc, 0);
    }
    vkDeviceWaitIdle(dev); [win close];
    printf("RESULT: %s\n", bad ? "presenting through NVK directly did NOT work" : "NVK can draw into a macOS window directly");
    return bad;
} }
