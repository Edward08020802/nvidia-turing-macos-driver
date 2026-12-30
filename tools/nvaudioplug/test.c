// Decision tests for policy.h (build.sh runs them before it builds the kext)
#include "policy.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
int main(void)
{
    unsigned n = 0;
    assert(P15AP_PRESENCE(0, 0) == 0x10EC10 && P15AP_PRESENCE(1, 0) == 0x10EC40 && P15AP_PRESENCE(3, 3) == 0x10ECAC); n += 3;
    for (unsigned p = 0; p < 4; p++) for (unsigned d = 0; d < 4; d++) { assert((P15AP_PRESENCE(p, d) & ~0xfffu) == P15AP_PAGE); n++; }
    assert(p15ap_sample(0) == P15AP_ABSENT && p15ap_sample(1) == P15AP_ABSENT && p15ap_sample(2) == P15AP_ABSENT); n += 3;
    assert(p15ap_sample(3) == P15AP_PRESENT && p15ap_sample(0x08000003) == P15AP_PRESENT); n += 2;
    assert(p15ap_sample(0xffffffff) == P15AP_UNREADABLE && p15ap_sample(0xbadf1100) == P15AP_UNREADABLE && p15ap_sample(0xbad00200) == P15AP_UNREADABLE); n += 3;
    assert(p15ap_output_index("NMXAudio:04:00.1/0.0.0:out") == 0 && p15ap_output_index("NMXAudio:04:00.1/0.0.3:out") == 3); n += 2;
    const char *bad[] = { 0, "", "NMXAudio:", "NMXAudio:04:00.1/0.0.4:out", "NMXAudio:04:00.1/0.0.1:in", "NMXAudio:04:00.1/1.0.1:out", "NMXAudio:04:00.1/0.0.",
        "NMXAudio:04:00.1/0.0.10:out", "VoodooHDAEngine:pci8086,6c8:0", "NMXAudio:04:00.1/0.0.1:outx", "AppleUSBAudioEngine:Lenovo:ThinkPad USB-C Dock Audio:000000000000:2" };
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) { assert(p15ap_output_index(bad[i]) == -1); n++; }
    // starts hidden, shows on the first good poll, a mode change shorter than HIDE_AFTER polls does not flicker, unplug hides once
    struct p15ap_state s = { 0, 0 };
    assert(!p15ap_step(&s, P15AP_ABSENT) && !s.visible); assert(p15ap_step(&s, P15AP_PRESENT) && s.visible); assert(!p15ap_step(&s, P15AP_PRESENT)); n += 3;
    for (int i = 0; i < P15AP_HIDE_AFTER - 1; i++) { assert(!p15ap_step(&s, P15AP_ABSENT) && s.visible); n++; }
    assert(!p15ap_step(&s, P15AP_PRESENT) && s.visible); n++;
    for (int i = 0; i < 50; i++) { assert(!p15ap_step(&s, P15AP_UNREADABLE) && s.visible); n++; }        // GPU asleep: keep
    for (int i = 0; i < P15AP_HIDE_AFTER - 1; i++) { assert(!p15ap_step(&s, P15AP_ABSENT)); n++; }
    assert(p15ap_step(&s, P15AP_ABSENT) && !s.visible); assert(!p15ap_step(&s, P15AP_ABSENT) && !p15ap_step(&s, P15AP_UNREADABLE) && !s.visible); n += 2;
    // random polls against a plain model: visible <=> no run of HIDE_AFTER absents since the last present
    srandom(1); struct p15ap_state r = { 0, 0 }; int vis = 0, run = 0;
    for (int i = 0; i < 200000; i++) { int v = (int)(random() % 3), was = vis;
        if (v == P15AP_PRESENT) { vis = 1; run = 0; } else if (v == P15AP_ABSENT && vis && ++run >= P15AP_HIDE_AFTER) { vis = 0; run = 0; }
        assert(p15ap_step(&r, v) == (vis != was) && r.visible == vis); n++; }
    printf("ok  %u decision checks\n", n);
    return 0;
}
