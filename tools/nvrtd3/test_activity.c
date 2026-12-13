// Host test for nv_rtd3_activity.h (the nvrtd3 power-off decisions). Build and run:
//   clang -Wall -Wextra -Werror -I build/nvrtd3-src/kexts/NVRM tools/nvrtd3/test_activity.c -o build/nvrtd3/test_activity && build/nvrtd3/test_activity
// (build.sh's patched stage runs it against the patched header.)
#include <stdio.h>
#include "nv_rtd3_activity.h"

static int fails;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); fails++; } } while (0)

int main(void)
{
    struct nv_rtd3a_in in = { 0, 0, 0, 0, 1, 0, 0, 60 };
    unsigned idle = 0;
    // quiet: counts up, powers off at the limit, not before
    for (int i = 0; i < 59; i++) CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_NONE);
    CHECK(idle == 59);
    CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_POWER_OFF);
    // anything busy resets the count and never powers off
    idle = 59; in.user_channels = 1; CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_NONE); CHECK(idle == 0); in.user_channels = 0;
    idle = 59; in.heads_lit = 1;     CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_NONE); CHECK(idle == 0); in.heads_lit = 0;
    idle = 59; in.recent_call = 1;   CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_NONE); CHECK(idle == 0); in.recent_call = 0;
    // manual mode: never by itself, only on request, and a request does not override busy
    in.auto_on = 0; idle = 0;
    for (int i = 0; i < 600; i++) CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_NONE);
    in.off_requested = 1; CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_POWER_OFF);
    in.user_channels = 2; CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_NONE); in.user_channels = 0; in.off_requested = 0;
    // a zero limit never powers off by itself
    in.auto_on = 1; in.idle_limit_s = 0; idle = 1000; CHECK(nv_rtd3a_decide(0, &idle, &in, 1) == NV_RTD3A_NONE); in.idle_limit_s = 60;
    // off: stays off while nothing waits; comes back for waiters, requests or a display
    idle = 0;
    CHECK(nv_rtd3a_decide(1, &idle, &in, 1) == NV_RTD3A_NONE);
    in.waiters = 1;        CHECK(nv_rtd3a_decide(1, &idle, &in, 1) == NV_RTD3A_POWER_ON); in.waiters = 0;
    in.wake_requested = 1; CHECK(nv_rtd3a_decide(1, &idle, &in, 1) == NV_RTD3A_POWER_ON); in.wake_requested = 0;
    in.heads_lit = 1;      CHECK(nv_rtd3a_decide(1, &idle, &in, 1) == NV_RTD3A_POWER_ON); in.heads_lit = 0;
    // channels/recent calls are not wake reasons while off (they cannot appear without a call that waits at the gate)
    in.user_channels = 1; in.recent_call = 1; CHECK(nv_rtd3a_decide(1, &idle, &in, 1) == NV_RTD3A_NONE);
    printf("%s (%d failure(s))\n", fails ? "FAIL" : "PASS", fails);
    return fails != 0;
}
