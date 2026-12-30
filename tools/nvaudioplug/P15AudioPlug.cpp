// P15AudioPlug.kext: shows an NVIDIA HDMI/DisplayPort sound output only while a monitor with sound is on that connector.
//
// NMXAudio (nullmoth, no source here) publishes one output per audio pin of the GPU, plugged or not: four entries named
// "NVIDIA (0x0094) (HDMI/DP 8ch)". This driver attaches to each NMXAudioEngine whose controller is an NVIDIA HD Audio
// function, and sets Apple's own IOAudioEngineIsHidden on it. macOS leaves a hidden engine out of the device list and never
// makes it the default. NMXAudio and the display driver are not changed.
//
// Is something plugged in: the GPU's own HDA presence register of that pin (policy.h), written by RM for the audio driver
// whenever a head with a sound-capable monitor goes on or off. Read-only, every 2 s, never while NVRM says the GPU is
// suspended or cut from power, and never before NVRM is up. NMXAudio plays through device entry 0, so only entry 0 counts.
//
// Read back: ioreg -rc P15AudioPlug -d1   (P15AP-Visible, P15AP-Presence = entries 0-3 of this pin, P15AP-State)
// Boot-arg -p15apoff: attach to nothing, all four outputs show as before.
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOCommandGate.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <IOKit/audio/IOAudioEngine.h>
#include <IOKit/audio/IOAudioDefines.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOTimerEventSource.h>
#include <pexpert/pexpert.h>
#include "policy.h"

#define super IOService

static constexpr uint32_t kPollMs = 2000, kWakeMs = 8000;

class P15AudioPlug : public IOService {
    OSDeclareDefaultStructors(P15AudioPlug)
public:
    bool start(IOService *provider) override;
    bool willTerminate(IOService *provider, IOOptionBits options) override;
    void stop(IOService *provider) override;
    void free() override;
private:
    IOAudioEngine *fEngine;     // provider, not retained (attached)
    IOPCIDevice *fGpu;          // retained
    IOService *fNvrm;           // retained
    IOMemoryMap *fMap;          // the one page with the presence registers
    IONotifier *fSleep;
    IOWorkLoop *fLoop;          // own loop: every poll and every start/stop of the timer runs on it
    IOTimerEventSource *fTimer;
    p15ap_state fState;
    int fPin;
    uint32_t fRaw[P15AP_ENTRIES];
    const char *fText;
    bool fSeen;
    volatile SInt32 fStopping;
    bool fAsleep;

    void arm(uint32_t ms) { if (!OSAddAtomic(0, &fStopping) && !fAsleep) fTimer->setTimeoutMS(ms); }
    void dropTimer();
    void publish();
    void state(const char *text) { if (fText != text) { fText = text; setProperty("P15AP-State", text); } }
    bool gpuReadable();
    void poll();
    static void fire(OSObject *me, IOTimerEventSource *) { static_cast<P15AudioPlug *>(me)->poll(); }
    static IOReturn sleepGated(OSObject *me, void *asleep, void *, void *, void *);
    static IOReturn publishGated(OSObject *owner, void *hidden, void *, void *, void *);
    static IOReturn sleepWake(void *me, void *, UInt32 type, IOService *, void *, vm_size_t);
};
OSDefineMetaClassAndStructors(P15AudioPlug, IOService)

static IOPCIDevice *pciAbove(IORegistryEntry *e)
{
    for (; e; e = e->getParentEntry(gIOServicePlane)) if (auto p = OSDynamicCast(IOPCIDevice, e)) return p;
    return nullptr;
}

// The display function (0) of the card this audio function belongs to: same bridge, same device number. Retained.
static IOPCIDevice *copyGpu(IOPCIDevice *hda)
{
    auto bridge = hda->getParentEntry(gIOServicePlane);
    auto it = bridge ? bridge->getChildIterator(gIOServicePlane) : nullptr;
    if (!it) return nullptr;
    IOPCIDevice *found = nullptr;
    while (auto o = it->getNextObject()) {
        auto p = OSDynamicCast(IOPCIDevice, o);
        if (!p || p->getBusNumber() != hda->getBusNumber() || p->getDeviceNumber() != hda->getDeviceNumber() || p->getFunctionNumber()) continue;
        p->retain(); found = p; break;
    }
    it->release();
    return found;
}

static bool propertyIs(IORegistryEntry *e, const char *key, const char *value)
{
    OSObject *o = e->copyProperty(key);
    auto s = OSDynamicCast(OSString, o);
    bool same = s && s->isEqualTo(value);
    OSSafeReleaseNULL(o);
    return same;
}

bool P15AudioPlug::start(IOService *provider)
{
    int off = 0;
    if (PE_parse_boot_argn("-p15apoff", &off, sizeof off)) return false;
    fEngine = OSDynamicCast(IOAudioEngine, provider);
    IOPCIDevice *hda = pciAbove(provider);
    if (!fEngine || !hda || (hda->configRead32(kIOPCIConfigVendorID) & 0xffff) != 0x10de) return false;   // not the laptop's own sound chip
    OSObject *o = provider->copyProperty(kIOAudioEngineGlobalUniqueIDKey);
    auto uid = OSDynamicCast(OSString, o);
    fPin = p15ap_output_index(uid ? uid->getCStringNoCopy() : nullptr);
    OSSafeReleaseNULL(o);
    if (fPin < 0) return false;
    fGpu = copyGpu(hda);
    if (!fGpu || !super::start(provider)) return false;                      // free() drops fGpu
    fLoop = IOWorkLoop::workLoop();
    fTimer = fLoop ? IOTimerEventSource::timerEventSource(this, fire) : nullptr;
    if (!fTimer || fLoop->addEventSource(fTimer) != kIOReturnSuccess) { dropTimer(); super::stop(provider); return false; }
    fSleep = registerPrioritySleepWakeInterest(sleepWake, this, nullptr);
    if (!fSleep) { dropTimer(); super::stop(provider); return false; }                    // never read a GPU that may be asleep
    setProperty("P15AP-Pin", (unsigned long long)fPin, 32);
    state("waiting for the GPU driver");
    publish();                                                               // hidden from the start
    arm(kPollMs);
    return true;
}

bool P15AudioPlug::willTerminate(IOService *provider, IOOptionBits options)
{
    OSCompareAndSwap(0, 1, &fStopping);
    return super::willTerminate(provider, options);
}

void P15AudioPlug::stop(IOService *provider)
{
    OSCompareAndSwap(0, 1, &fStopping);
    if (fSleep) { fSleep->remove(); fSleep = nullptr; }
    dropTimer();
    super::stop(provider);
}

void P15AudioPlug::free()
{
    dropTimer();
    OSSafeReleaseNULL(fLoop);
    OSSafeReleaseNULL(fMap);
    OSSafeReleaseNULL(fNvrm);
    OSSafeReleaseNULL(fGpu);
    super::free();
}

// removeEventSource closes the loop's gate, so a poll that is running ends first and none starts after it.
void P15AudioPlug::dropTimer()
{
    if (!fTimer) return;
    fTimer->cancelTimeout();
    fLoop->removeEventSource(fTimer);
    OSSafeReleaseNULL(fTimer);
}

// Runs with the loop's gate closed: no poll is in progress, and after the flag none starts.
IOReturn P15AudioPlug::sleepGated(OSObject *target, void *asleep, void *, void *, void *)
{
    auto me = static_cast<P15AudioPlug *>(target);
    const bool was = me->fAsleep;
    me->fAsleep = asleep != nullptr;
    if (me->fAsleep) me->fTimer->cancelTimeout(); else if (was) me->arm(kWakeMs);
    return kIOReturnSuccess;
}

IOReturn P15AudioPlug::sleepWake(void *target, void *, UInt32 type, IOService *, void *, vm_size_t)
{
    auto me = static_cast<P15AudioPlug *>(target);
    if (type == kIOMessageSystemWillSleep || type == kIOMessageSystemHasPoweredOn)
        me->fLoop->runAction(sleepGated, me, type == kIOMessageSystemWillSleep ? me : nullptr);
    return kIOReturnSuccess;                                                 // 0 = acknowledged, no delay asked for
}

// Up, awake and powered, as NVRM itself reports it. Maps the register page on the first yes.
bool P15AudioPlug::gpuReadable()
{
    if (!fNvrm) {
        auto it = fGpu->getClientIterator();
        while (auto c = it ? it->getNextObject() : nullptr) {
            auto s = OSDynamicCast(IOService, c);
            if (s && s->metaCast("NVRM")) { s->retain(); fNvrm = s; break; }
        }
        OSSafeReleaseNULL(it);
    }
    if (!fNvrm || fNvrm->isInactive() || !propertyIs(fNvrm, "nvrm-autogo", "up")) { state("waiting for the GPU driver"); return false; }
    if (!propertyIs(fNvrm, "nvrm-pm", "running") || propertyIs(fGpu, "nvrm-rtd3", "off")) { state("GPU suspended"); return false; }
    if (!fMap) {
        IODeviceMemory *bar0 = fGpu->getDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0);
        if (bar0 && bar0->getLength() >= P15AP_PAGE + 0x1000)
            fMap = bar0->createMappingInTask(kernel_task, 0, kIOMapAnywhere | kIOMapInhibitCache | kIOMapReadOnly, P15AP_PAGE, 0x1000);
        if (!fMap) { state("no access to the GPU registers"); return false; }
    }
    return true;
}

void P15AudioPlug::poll()
{
    if (OSAddAtomic(0, &fStopping) || fAsleep || fEngine->isInactive()) return;
    if (gpuReadable()) {
        auto regs = reinterpret_cast<volatile const uint32_t *>(fMap->getVirtualAddress());
        uint32_t now[P15AP_ENTRIES];
        for (unsigned e = 0; e < P15AP_ENTRIES; e++) now[e] = regs[(P15AP_PRESENCE((unsigned)fPin, e) - P15AP_PAGE) / 4];
        if (!fSeen || memcmp(now, fRaw, sizeof now)) { fSeen = true; memcpy(fRaw, now, sizeof now); setProperty("P15AP-Presence", now, sizeof now); }
        state("watching");
        if (p15ap_step(&fState, p15ap_sample(now[0]))) publish();
    }
    arm(kPollMs);
}

// On the engine's own work loop, like every other change of an audio engine.
IOReturn P15AudioPlug::publishGated(OSObject *owner, void *hidden, void *, void *, void *)
{
    auto engine = OSDynamicCast(IOAudioEngine, owner);
    if (!engine || engine->isInactive()) return kIOReturnNotReady;
    engine->beginConfigurationChange();
    engine->setProperty(kIOAudioEngineIsHiddenKey, hidden ? kOSBooleanTrue : kOSBooleanFalse);
    engine->completeConfigurationChange();                                   // tells CoreAudio to read the engine again
    return kIOReturnSuccess;
}

void P15AudioPlug::publish()
{
    IOCommandGate *gate = fEngine->getCommandGate();
    if (!gate) return;
    const bool visible = fState.visible;
    IOReturn r = gate->runAction(publishGated, reinterpret_cast<void *>(visible ? 0ul : 1ul));
    setProperty("P15AP-Visible", visible);
    IOLog("P15AudioPlug: output %d %s (0x%x)\n", fPin, visible ? "shown, a monitor with sound is attached" : "hidden, nothing attached", r);
}
