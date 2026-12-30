// test.c: the two decisions of the dock power change (nvrm_scanoutce.h, nvrm_quiet.h), checked in user space.
#include <stdio.h>
#include "nvrm_scanoutce.h"
#include "nvrm_quiet.h"
static int bad, n;
#define T(c) do { n++; if (!(c)) { bad++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)
int main(void)
{
    const struct nvrm_sce_frame dock = { 3440, 1440, 13824, 19906560, 3440, 1440, 13824, 1, 0, 1 };
    struct nvrm_sce_frame f = dock; unsigned long long len = 0;
    T(nvrm_sce_check(&f, &len) == NVRM_SCE_OK && len == 19906560ull);
    f = dock; f.bgra = 0;            T(nvrm_sce_check(&f, &len) == NVRM_SCE_FORMAT);
    f = dock; f.dst30bit = 1;        T(nvrm_sce_check(&f, &len) == NVRM_SCE_FORMAT);
    f = dock; f.dstHasOffset = 0;    T(nvrm_sce_check(&f, &len) == NVRM_SCE_OLDFB);
    f = dock; f.width = 0;           T(nvrm_sce_check(&f, &len) == NVRM_SCE_SIZE);
    f = dock; f.dstHeight = 1080;    T(nvrm_sce_check(&f, &len) == NVRM_SCE_SIZE);
    f = dock; f.width = f.dstWidth = 20000; T(nvrm_sce_check(&f, &len) == NVRM_SCE_SIZE);
    f = dock; f.dstPitch = 13760;    T(nvrm_sce_check(&f, &len) == NVRM_SCE_PITCH);
    f = dock; f.pitch = f.dstPitch = 13000; T(nvrm_sce_check(&f, &len) == NVRM_SCE_PITCH);
    f = dock; f.vramBytes--;         T(nvrm_sce_check(&f, &len) == NVRM_SCE_BYTES);
    // sleeps: always > 0 and bounded, the first covers most of the usual time, never all of it
    for (unsigned u = 0; u < 100000; u += 37) for (unsigned s = 0; s < 3; s++) {
        const unsigned w = nvrm_sce_sleep_us(u, s); T(w >= 100 && w <= 3000 && (u <= 200 || s || w < u)); }
    // quiet: ends before the next vblank by the margin, never more than a period away; 60 Hz in ns
    const unsigned long long P = 16674000, A = 1000000000, M = 400000, L = 5000000000ull;
    for (unsigned long long d = 0; d < 60 * P; d += 9973 * 7) {
        const unsigned long long now = L + d, q = nvrmQuietUntil(now, L, P, A, M);
        const unsigned long long next = L + (d / P + 1) * P;
        T(d > A ? q == 0 : (q == 0 ? next - now <= M : (q > now && q == next - M && q - now < P)));
    }
    T(nvrmQuietUntil(L, 0, P, A, M) == 0); T(nvrmQuietUntil(L, L, 0, A, M) == 0); T(nvrmQuietUntil(L - 1, L, P, A, M) == 0);
    // a wrong phase corrects itself: when the flip lands before the sleep ends, the wake-up time becomes the new phase, 0.4 ms earlier
    unsigned long long truePhase = 0, est = 6000000; int k = 0;
    for (; k < 60; k++) { unsigned long long v = L + (k + 1) * P + truePhase, now = v - P + 3000000, last = L + k * P + est;
        if (last > now) last -= P;
        const unsigned long long q = nvrmQuietUntil(now, last, P, A, M), seen = q > v ? q : v + 100000; est = (seen - L) % P; if (est <= 500000) break; }
    T(k < 40);
    printf("%d checks, %d failed\n", n, bad);
    return bad != 0;
}
