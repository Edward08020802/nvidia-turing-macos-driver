// Show/hide decision of P15AudioPlug, kept apart from the kext so test.c can run it in user space.
#ifndef P15AP_POLICY_H
#define P15AP_POLICY_H
#include <stdint.h>

// open-gpu-doc manuals/turing/tu104/dev_hdacodec.ref.txt: NV_HDACODEC_AUDIO_HDA_PRESENCE_PW_DE(pin widget, device entry)
#define P15AP_PAGE        0x0010E000u
#define P15AP_PRESENCE(pw, de) (0x0010EC10u + (pw) * 48u + (de) * 4u)
#define P15AP_PINS        4u
#define P15AP_ENTRIES     4u
#define P15AP_PD          1u    // a sink is attached
#define P15AP_ELDV        2u    // its audio description (ELD) is valid, i.e. it takes sound and the head is on
#define P15AP_HIDE_AFTER  4     // polls without a sink before the output goes: a mode change drops the ELD for a moment

enum { P15AP_ABSENT = 0, P15AP_PRESENT = 1, P15AP_UNREADABLE = 2 };

// A register read on a GPU that is off or refuses the access gives all ones or 0xbadXXXXX: that says nothing about plugs.
static inline int p15ap_sample(uint32_t v)
{
    if (v == 0xffffffffu || (v >> 20) == 0xbadu) return P15AP_UNREADABLE;
    return (v & (P15AP_PD | P15AP_ELDV)) == (P15AP_PD | P15AP_ELDV) ? P15AP_PRESENT : P15AP_ABSENT;
}

struct p15ap_state { int visible, misses; };

// One poll. Returns 1 when `visible` changed. Unreadable keeps what is shown.
static inline int p15ap_step(struct p15ap_state *s, int sample)
{
    if (sample == P15AP_UNREADABLE) return 0;
    if (sample == P15AP_PRESENT) { s->misses = 0; if (s->visible) return 0; s->visible = 1; return 1; }
    if (!s->visible) return 0;
    if (++s->misses < P15AP_HIDE_AFTER) return 0;
    s->visible = 0; s->misses = 0; return 1;
}

// "NMXAudio:04:00.1/0.0.2:out" -> 2 (codec 0, audio function 0, output number = pin widget), -1 for anything else
static inline int p15ap_output_index(const char *uid)
{
    const char *want = "NMXAudio:", *p = uid;
    if (!uid) return -1;
    while (*want) if (*p++ != *want++) return -1;
    while (*p && *p != '/') p++;
    if (p[0] != '/' || p[1] != '0' || p[2] != '.' || p[3] != '0' || p[4] != '.') return -1;
    if (p[5] < '0' || p[5] >= (char)('0' + P15AP_PINS)) return -1;
    if (p[6] != ':' || p[7] != 'o' || p[8] != 'u' || p[9] != 't' || p[10]) return -1;
    return p[5] - '0';
}
#endif
