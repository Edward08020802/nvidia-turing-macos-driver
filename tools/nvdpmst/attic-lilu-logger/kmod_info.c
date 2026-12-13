// Module info that Xcode normally generates for a kext. libkmod's _start/_stop call _realmain/_antimain,
// which are the Lilu plugin entry points from Lilu's plugin_start.cpp (Xcode's MODULE_START/MODULE_STOP).
#include <mach/mach_types.h>

extern kern_return_t _start(kmod_info_t *ki, void *data);
extern kern_return_t _stop(kmod_info_t *ki, void *data);
extern kern_return_t P15SleepGuard_kern_start(kmod_info_t *ki, void *data);
extern kern_return_t P15SleepGuard_kern_stop(kmod_info_t *ki, void *data);

__attribute__((visibility("default"))) KMOD_EXPLICIT_DECL(org.irisxemetal.P15SleepGuard, "1.0.0", _start, _stop)
__private_extern__ kmod_start_func_t *_realmain = P15SleepGuard_kern_start;
__private_extern__ kmod_stop_func_t *_antimain = P15SleepGuard_kern_stop;
__private_extern__ int _kext_apple_cc = __APPLE_CC__;
