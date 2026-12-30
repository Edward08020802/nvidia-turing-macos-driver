// test-noblack.c: replays frames through the driver's rules for the accelerator lock (nvrm_noblack.h): black pictures and dropped frames.
#include <stdio.h>
#include "nvrm_noblack.h"
static int bad, n;
#define T(c) do { n++; if (!(c)) { bad++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)
enum { OLD, V1, NOW };   // before | installed 20:24 (waits 20/40/60 ms) | lock-free
struct seen { int shown, dropped, black; unsigned long long us; unsigned longest; };
// A transaction: 5 ms waiting for the composite with the pipe's gate closed, then the lock (or not), then a 1.5 ms copy. The accelerator's
// thread finishes the previous transaction 0..span us after this one began: it takes the lock and wants the gate, so it keeps the lock until
// performTransaction returns. `other` = percent of the frames that meet a program holding the lock for 1.5 ms without wanting the gate.
static struct seen play(int rule, unsigned span, unsigned other, int frames)
{
    struct seen r = { 0, 0, 0, 0, 0 }; unsigned held = 0, x = 12345; unsigned long long t = 0;
    for (int i = 0; i < frames; i++) {
        x = x * 1103515245u + 12345u; const unsigned at = span ? (x >> 8) % span : ~0u;
        x = x * 1103515245u + 12345u; const unsigned freeAt = (x >> 8) % 100 < other ? 6500 : 0;
        unsigned us = 5000; const int inverted = at < us; int got = rule == NOW;
        if (!got) {
            const unsigned limit = rule == OLD ? 16000 : held == 0 ? 20000 : held == 1 ? 40000 : 60000, step = rule == OLD ? 1000 : 250;
            unsigned w = 0; for (;;) { if (!inverted && us + w >= freeAt) { got = 1; break; } if (w >= limit) break; w += step; }
            us += w;
        }
        if (got) { us += 1500; r.shown++; held = 0; }
        else { held++; if (rule == OLD && held > 4) { held = 0; r.black++; } else r.dropped++; }
        if (us > r.longest) r.longest = us;
        const unsigned long long end = t + us, next = (end / 16674 + 1) * 16674; t = next;
    }
    r.us = t; return r;
}
int main(void)
{
    for (unsigned h = 0; h < 100000; h++) { T(nvrm_nb_after_miss(1, h) == NVRM_NB_HOLD); T(nvrm_nb_after_miss(0, h) == (h > 4 ? NVRM_NB_COPY_ANYWAY : NVRM_NB_HOLD)); }
    int a = 0, b = 0;   // two different resources
    T(nvrm_nb_lockfree(&a, &a)); T(!nvrm_nb_lockfree(&a, &b)); T(!nvrm_nb_lockfree(0, 0)); T(!nvrm_nb_lockfree(0, &a)); T(!nvrm_nb_lockfree(&a, 0));
    T(NVRM_NB_LOCK_US >= 10 * NVRM_NB_STEP_US && NVRM_NB_LOCK_US < 8000);
    static const char *name[] = { "before", "20:24 ", "now   " };
    static const unsigned loads[][2] = { {0, 0}, {0, 30}, {50000, 10}, {12000, 10}, {8000, 30}, {5000, 0} };
    for (unsigned i = 0; i < sizeof loads / sizeof loads[0]; i++) {
        struct seen s[3];
        printf("the two threads meet in %3u%% of the frames, lock busy anyway in %2u%%:\n", loads[i][0] ? 5000 * 100 / loads[i][0] : 0, loads[i][1]);
        for (int v = OLD; v <= NOW; v++) { s[v] = play(v, loads[i][0], loads[i][1], 6000);
            printf("   %s %5.1f pictures/s, dropped %4.1f%%, black %3d, longest hold-up %2u ms\n", name[v], s[v].shown * 1e6 / s[v].us, s[v].dropped / 60., s[v].black, s[v].longest / 1000); }
        T(s[NOW].black == 0 && s[NOW].dropped == 0 && s[NOW].longest < 8000); T(s[NOW].shown * 1e6 / s[NOW].us > 59.9);
        if (loads[i][0]) { T(s[OLD].dropped > 0); T(s[V1].dropped > 0 && s[V1].black == 0); T(s[V1].longest > s[OLD].longest); }   // the replay must show both faults
    }
    printf("%d checks, %d failed\n", n, bad);
    return bad != 0;
}
