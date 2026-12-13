#include <Headers/kern_api.hpp>
#include <Headers/kern_util.hpp>
#include <Headers/plugin_start.hpp>
#include <IOKit/IOLib.h>

static const char *bootargOff[]  = { "-p15mstoff" };
static const char *bootargDebug[] = { "-p15mstdbg" };
static const char *bootargBeta[] = { "-p15mstbeta" };

static KernelPatcher::KextInfo kextNVRMFB {
    "com.nullmoth.NVRMFB",
    nullptr,
    0,
    {true, true},
    {},
    KernelPatcher::KextInfo::Unloaded
};

struct NvKmsKapiEventHeader {
    uint32_t type;
    uint32_t pad;
    void    *privateData;
    union {
        struct { uint32_t display; } dpyChanged;
        struct { uint32_t display; } dynamicDpyConnected;
    } u;
};

static constexpr uint32_t kMaxTrackedMst = 8;
static uint32_t gTrackedMstDisplays[kMaxTrackedMst] = {};
static uint32_t gTrackedMstCount = 0;

static mach_vm_address_t origEventCallback = 0;
static mach_vm_address_t origHotplugFire   = 0;

static void recordMstDisplay(uint32_t dpy) {
    if (dpy == 0) return;
    for (uint32_t i = 0; i < gTrackedMstCount; i++) {
        if (gTrackedMstDisplays[i] == dpy) return;
    }
    if (gTrackedMstCount < kMaxTrackedMst) {
        gTrackedMstDisplays[gTrackedMstCount++] = dpy;
        IOLog("P15NVDPMSTFix: captured dynamic MST display handle 0x%x (total=%u)\n",
              dpy, gTrackedMstCount);
    }
}

static void wrappedEventCallback(const NvKmsKapiEventHeader *ev) {
    if (ev != nullptr) {
        if (ev->type == 1) {
            IOLog("P15NVDPMSTFix: DYNAMIC_DPY_CONNECTED handle=0x%x fb=%p\n",
                  ev->u.dynamicDpyConnected.display, ev->privateData);
            recordMstDisplay(ev->u.dynamicDpyConnected.display);
        } else if (ev->type == 0) {
            IOLog("P15NVDPMSTFix: DPY_CHANGED handle=0x%x\n", ev->u.dpyChanged.display);
            recordMstDisplay(ev->u.dpyChanged.display);
        }
    }
    if (origEventCallback) {
        reinterpret_cast<void (*)(const NvKmsKapiEventHeader *)>(origEventCallback)(ev);
    }
}

static void wrappedHotplugFire(void *owner, void *src) {
    if (gTrackedMstCount > 0) {
        IOLog("P15NVDPMSTFix: hotplugFire running with %u tracked MST handle(s)\n", gTrackedMstCount);
    }
    if (origHotplugFire) {
        reinterpret_cast<void (*)(void *, void *)>(origHotplugFire)(owner, src);
    }
}

static void onPatcherLoad(void *, KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size) {
    if (index != kextNVRMFB.loadIndex) return;

    KernelPatcher::RouteRequest requests[] = {
        KernelPatcher::RouteRequest(
            "__ZN19NVRMNVDAFramebuffer13eventCallbackEPK14NvKmsKapiEvent",
            wrappedEventCallback,
            origEventCallback
        ),
        KernelPatcher::RouteRequest(
            "__ZN19NVRMNVDAFramebuffer11hotplugFireEPvS0_",
            wrappedHotplugFire,
            origHotplugFire
        )
    };

    if (patcher.routeMultiple(index, requests, arrsize(requests), address, size)) {
        IOLog("P15NVDPMSTFix: routed NVRMFB eventCallback + hotplugFire\n");
    } else {
        IOLog("P15NVDPMSTFix: failed to route NVRMFB symbols\n");
    }
}

PluginConfiguration ADDPR(config) {
    xStringify(PRODUCT_NAME),
    parseModuleVersion(xStringify(MODULE_VERSION)),
    LiluAPI::AllowNormal,
    bootargOff,
    arrsize(bootargOff),
    bootargDebug,
    arrsize(bootargDebug),
    bootargBeta,
    arrsize(bootargBeta),
    KernelVersion::Catalina,
    KernelVersion::Tahoe,
    []() {
        lilu.onKextLoadForce(&kextNVRMFB, 1, onPatcherLoad);
    }
};
