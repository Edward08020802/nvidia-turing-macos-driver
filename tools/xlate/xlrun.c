// xlrun <libnvmtl_translate.dylib> <stage> <file.ll>... : run nullmoth's translator on saved AIR text (e.g. the plugin's
// failed-air captures), the way the plugin calls it (nvmtl_translate), and report OK + SPIR-V size or the refusal.
// -o <dir> writes <name>.spv next to each OK result.
// -s w,w,... sets a compute stage-input layout first (nvmtl_translate_set_kernel_stage_in words, as the plugin builds them)
// -e w,w,w,w sets nvmtl_translate_set_kernel_stage_in_ext ([flags, MTLIndexType, index buffer, region buffer]).
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
typedef int (*xl_fn)(const char *, const char *, uint8_t **, size_t *, char *, size_t);
typedef void (*xl_free_fn)(uint8_t *, size_t);
typedef uint32_t (*xl_words_fn)(const uint32_t *, uint32_t);
static uint32_t parse_words(const char *s, uint32_t *w, uint32_t cap) {
    uint32_t n = 0; char *end;
    while (*s && n < cap) { w[n++] = (uint32_t)strtoul(s, &end, 0); s = *end == ',' ? end + 1 : end; if (end == s && *s) break; }
    return n;
}
int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: xlrun <dylib> <stage> [-o dir] <file.ll>...\n"); return 2; }
    void *h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
    xl_fn xl = (xl_fn)dlsym(h, "nvmtl_translate"); xl_free_fn fr = (xl_free_fn)dlsym(h, "nvmtl_translate_free");
    if (!xl) { fprintf(stderr, "no nvmtl_translate\n"); return 2; }
    const char *odir = NULL; int bad = 0;
    for (int i = 3; i < argc; i++) {
        if (!strcmp(argv[i], "-o") && i + 1 < argc) { odir = argv[++i]; continue; }
        if ((!strcmp(argv[i], "-s") || !strcmp(argv[i], "-e")) && i + 1 < argc) {
            uint32_t w[256]; uint32_t n = parse_words(argv[i + 1], w, 256);
            const char *sym = argv[i][1] == 's' ? "nvmtl_translate_set_kernel_stage_in" : "nvmtl_translate_set_kernel_stage_in_ext";
            xl_words_fn f = (xl_words_fn)dlsym(h, sym);
            if (!f) { fprintf(stderr, "no %s in this build\n", sym); return 2; }
            printf("%s(%u words) -> %u\n", sym, n, f(w, n)); i++; continue;
        }
        FILE *f = fopen(argv[i], "rb"); if (!f) { perror(argv[i]); bad++; continue; }
        fseek(f, 0, SEEK_END); long n = ftell(f); rewind(f);
        char *t = malloc(n + 1); fread(t, 1, n, f); t[n] = 0; fclose(f);
        uint8_t *out = NULL; size_t len = 0; char err[4096] = {0};
        int r = xl(t, argv[2], &out, &len, err, sizeof err);
        const char *base = strrchr(argv[i], '/'); base = base ? base + 1 : argv[i];
        if (r == 0) {
            printf("OK      %s  %zu bytes SPIR-V\n", base, len);
            if (odir) { char p[2048]; snprintf(p, sizeof p, "%s/%s.spv", odir, base); FILE *o = fopen(p, "wb"); if (o) { fwrite(out, 1, len, o); fclose(o); } }
            if (fr) fr(out, len);
        } else { printf("REFUSED %s  %.300s\n", base, err); bad++; }
        free(t);
    }
    return bad ? 1 : 0;
}
