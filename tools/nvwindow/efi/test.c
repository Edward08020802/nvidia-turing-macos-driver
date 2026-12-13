/* Host test of NVWindowReserve.c against a fake firmware: `./build.sh test`.
 * The window is a 256 KB anonymous mapping at TEST_BASE; page ownership is simulated. Scenarios:
 *   A  systemd-boot's real header at the window (45 pages LoaderCode), tail 45..63 free except page 51
 *   B  window entirely free (OpenCore's own ReservedMemory case)
 *   C  window owned by something that is not an image linked there: nothing may be freed
 *   D  image header present but linked elsewhere (ImageBase != window): nothing may be freed */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#define TEST_BASE 0x200000000ULL
#define WIN_BASE TEST_BASE
#include "NVWindowReserve.c"

#define NOT_FOUND 0x800000000000000EULL
enum { FREE, LOADER, OTHER, RSVD };
static int state[64], frees, allocs;
static u64 var[8]; static int var_set; static u32 var_attr;

static EFIAPI u64 fake_alloc(u32 type, u32 mt, u64 pages, u64 *mem)
{
    allocs++;
    if (type != ALLOCATE_ADDRESS || mt != RESERVED_TYPE) return 0x8000000000000002ULL;
    u64 a = *mem; if (a < WIN_BASE || a + pages * 4096 > WIN_BASE + WIN_PAGES * 4096 || (a & 0xfff)) return NOT_FOUND;
    u64 first = (a - WIN_BASE) >> 12;
    for (u64 i = first; i < first + pages; i++) if (state[i] != FREE) return NOT_FOUND;
    for (u64 i = first; i < first + pages; i++) state[i] = RSVD;
    return 0;
}
static EFIAPI u64 fake_free(u64 mem, u64 pages)
{
    frees++;
    u64 first = (mem - WIN_BASE) >> 12;
    for (u64 i = first; i < first + pages; i++) if (state[i] == FREE) return NOT_FOUND;
    for (u64 i = first; i < first + pages; i++) state[i] = FREE;
    return 0;
}
static EFIAPI u64 fake_setvar(const u16 *n, const void *g, u32 at, u64 sz, const void *d)
{
    (void)n; (void)g; var_attr = at; if (sz == sizeof var) { memcpy(var, d, sz); var_set = 1; } return 0;
}

static u8 bs[0x200], rt[0x200], st[0x100];
static u8 sdboot[4096];

static int run(const char *tag, int expect_rsvd, int expect_frees)
{
    var_set = 0; frees = allocs = 0;
    memset(var, 0, sizeof var);
    efi_main(NULL, st);
    int r = 0; for (int i = 0; i < 64; i++) r += state[i] == RSVD;
    int ok = var_set && var_attr == 6 && var[0] == 0x313030305257564EULL && (int)var[7] == r && r == expect_rsvd && frees == expect_frees;
    printf("%s %s: reserved %d (expect %d), FreePages calls %d (expect %d), var [%llx %llx %llu %llx %llx %llu %llx %llu]\n",
           ok ? "PASS" : "FAIL", tag, r, expect_rsvd, frees, expect_frees,
           var[0], var[1], var[2], var[3], var[4], var[5], var[6], var[7]);
    return ok;
}

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "usage: test systemd-bootx64.efi\n"); return 2; }
    FILE *f = fopen(argv[1], "rb"); if (!f || fread(sdboot, 1, sizeof sdboot, f) != sizeof sdboot) { perror(argv[1]); return 2; }
    fclose(f);
    void *w = mmap((void *)WIN_BASE, 64 * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
    if (w != (void *)WIN_BASE) { perror("mmap"); return 2; }
    *(void **)(bs + BS_ALLOC_PAGES) = (void *)fake_alloc; *(void **)(bs + BS_FREE_PAGES) = (void *)fake_free;
    *(void **)(rt + RT_SET_VARIABLE) = (void *)fake_setvar;
    *(void **)(st + ST_BOOT) = bs; *(void **)(st + ST_RUNTIME) = rt;
    u32 pe = *(u32 *)(sdboot + 0x3c);
    int ok = 1;

    /* A: the real systemd-boot header, rebased to the test window */
    memcpy(w, sdboot, sizeof sdboot); *(u64 *)((u8 *)w + pe + 24 + 24) = WIN_BASE;
    for (int i = 0; i < 64; i++) state[i] = i < 45 ? LOADER : (i == 51 ? OTHER : FREE);
    ok &= run("A systemd-boot + tail (page 51 taken)", 63, 1);
    if (state[51] != OTHER) { puts("FAIL A: page 51 changed owner"); ok = 0; }
    /* B: nothing there */
    memset(w, 0, 64 * 4096); for (int i = 0; i < 64; i++) state[i] = FREE;
    ok &= run("B empty window", 64, 0);
    /* C: owned by something else, no image */
    for (int i = 0; i < 64; i++) state[i] = OTHER;
    ok &= run("C foreign owner, no image", 0, 0);
    /* D: image present but linked at another base */
    memcpy(w, sdboot, sizeof sdboot); *(u64 *)((u8 *)w + pe + 24 + 24) = 0x101300000ULL + 0x1000000ULL;
    for (int i = 0; i < 64; i++) state[i] = i < 45 ? LOADER : FREE;
    ok &= run("D image linked elsewhere", 0, 0);
    puts(ok ? "ALL PASS" : "SOME FAILED");
    return ok ? 0 : 1;
}
