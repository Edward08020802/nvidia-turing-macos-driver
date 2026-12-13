// Build: clang -O1 tools/nullmoth/vkmemprobe.c -o build/nullmoth/vkmemprobe
// Run:   VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json build/nullmoth/vkmemprobe [type] [MB ...]
//        (no args: every type at 1/4/16 MB; '1 4 8 12 16' = only type 1 at those sizes). Added 2026-12-05 (BAR1 heap check).
// Read-mostly Vulkan memory probe: lists memory types/heaps + VK_EXT_memory_budget, then for each memory type tries
// alloc/bind/map of a buffer at a few sizes and frees it at once. Shows which step fails and in which heap.
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void *H; typedef uint64_t NH;
typedef struct { uint32_t sType; const void *pNext; const char *name; uint32_t appVer; const char *engine; uint32_t engVer; uint32_t api; } AppInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; const AppInfo *app; uint32_t nLayers; const char *const *layers; uint32_t nExt; const char *const *ext; } InstInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, family, count; const float *prio; } QInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, nQ; const QInfo *q; uint32_t nLayers; const char *const *layers; uint32_t nExt; const char *const *ext; const void *features; } DevInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; uint64_t size; uint32_t usage, sharing, nFam; const uint32_t *fams; } BufInfo;
typedef struct { uint64_t size, align; uint32_t typeBits; } MemReq;
typedef struct { uint32_t sType; const void *pNext; uint64_t size; uint32_t typeIndex; } AllocInfo;
typedef struct { uint32_t nTypes; struct { uint32_t flags, heap; } types[32]; uint32_t nHeaps; struct { uint64_t size; uint32_t flags; } heaps[16]; } MemProps;
typedef struct { uint32_t sType; void *pNext; MemProps p; } MemProps2;
typedef struct { uint32_t sType; void *pNext; uint64_t budget[16]; uint64_t usage[16]; } Budget;

static void *lib;
#define F(ret, name, ...) ret (*name)(__VA_ARGS__) = (ret (*)(__VA_ARGS__))dlsym(lib, #name); if (!name) { printf("missing %s\n", #name); return 2; }

int main(int argc, char **argv) {
    int onlyType = argc > 1 ? atoi(argv[1]) : -1;
    const char *path = getenv("VKPROBE_LOADER"); if (!path) path = "/Library/GPUBundles/nvmtl/libvulkan.1.dylib";
    lib = dlopen(path, RTLD_NOW); if (!lib) { printf("cannot load %s: %s\n", path, dlerror()); return 2; }
    F(int, vkCreateInstance, const InstInfo *, const void *, H *)
    F(int, vkEnumeratePhysicalDevices, H, uint32_t *, H *)
    F(void, vkGetPhysicalDeviceMemoryProperties2, H, MemProps2 *)
    F(int, vkCreateDevice, H, const DevInfo *, const void *, H *)
    F(int, vkCreateBuffer, H, const BufInfo *, const void *, NH *)
    F(void, vkDestroyBuffer, H, NH, const void *)
    F(void, vkGetBufferMemoryRequirements, H, NH, MemReq *)
    F(int, vkAllocateMemory, H, const AllocInfo *, const void *, NH *)
    F(void, vkFreeMemory, H, NH, const void *)
    F(int, vkBindBufferMemory, H, NH, NH, uint64_t)
    F(int, vkMapMemory, H, NH, uint64_t, uint64_t, uint32_t, void **)
    F(void, vkUnmapMemory, H, NH)
    F(void, vkDestroyDevice, H, const void *)
    F(void, vkDestroyInstance, H, const void *)

    AppInfo app = { 0, 0, "vkmemprobe", 1, "none", 1, (1u << 22) | (3u << 12) };
    InstInfo ii = { 1, 0, 0, &app, 0, 0, 0, 0 };
    H inst = 0; int r = vkCreateInstance(&ii, 0, &inst); if (r) { printf("vkCreateInstance %d\n", r); return 1; }
    uint32_t n = 8; H pds[8]; vkEnumeratePhysicalDevices(inst, &n, pds);
    if (!n) { printf("no devices\n"); return 1; }
    H pd = pds[0];
    Budget bud; memset(&bud, 0, sizeof bud); bud.sType = 1000237000;
    MemProps2 mp2; memset(&mp2, 0, sizeof mp2); mp2.sType = 1000059006; mp2.pNext = &bud;
    vkGetPhysicalDeviceMemoryProperties2(pd, &mp2);
    MemProps *mp = &mp2.p;
    for (uint32_t h = 0; h < mp->nHeaps; h++)
        printf("heap %u: %llu MB flags 0x%x  budget %llu MB usage %llu MB\n", h, (unsigned long long)(mp->heaps[h].size >> 20), mp->heaps[h].flags,
               (unsigned long long)(bud.budget[h] >> 20), (unsigned long long)(bud.usage[h] >> 20));
    for (uint32_t t = 0; t < mp->nTypes; t++) {
        uint32_t f = mp->types[t].flags;
        printf("type %u: heap %u flags 0x%x%s%s%s%s\n", t, mp->types[t].heap, f, f & 1 ? " DEVICE_LOCAL" : "", f & 2 ? " HOST_VISIBLE" : "",
               f & 4 ? " HOST_COHERENT" : "", f & 8 ? " HOST_CACHED" : "");
    }
    float prio = 1; QInfo qi = { 2, 0, 0, 0, 1, &prio }; DevInfo di = { 3, 0, 0, 1, &qi, 0, 0, 0, 0, 0 };
    H dev = 0; r = vkCreateDevice(pd, &di, 0, &dev); if (r) { printf("vkCreateDevice %d\n", r); return 1; }
    BufInfo bi0 = { 12, 0, 0, 16u << 20, 0x1 | 0x2, 0, 0, 0 }; NH b0 = 0; vkCreateBuffer(dev, &bi0, 0, &b0);
    MemReq mr0; vkGetBufferMemoryRequirements(dev, b0, &mr0); vkDestroyBuffer(dev, b0, 0);
    int pick = -1; for (uint32_t t = 0; t < mp->nTypes; t++) if ((mr0.typeBits >> t & 1) && (mp->types[t].flags & 0x6) == 0x6) { pick = (int)t; break; }
    printf("16 MB TRANSFER buffer: typeBits 0x%x size %llu align %llu -> vkprobe picks type %d (heap %d)\n", mr0.typeBits,
           (unsigned long long)mr0.size, (unsigned long long)mr0.align, pick, pick >= 0 ? (int)mp->types[pick].heap : -1);
    uint64_t sizes[16] = { 1u << 20, 4u << 20, 16u << 20 }; int ns = 3;
    if (argc > 2) { ns = 0; for (int a = 2; a < argc && ns < 16; a++) sizes[ns++] = (uint64_t)atoi(argv[a]) << 20; }
    for (uint32_t t = 0; t < mp->nTypes; t++) {
        if (onlyType >= 0 && (int)t != onlyType) continue;
        int hv = mp->types[t].flags & 2;
        for (int s = 0; s < ns; s++) {
            BufInfo bi = { 12, 0, 0, sizes[s], 0x1 | 0x2, 0, 0, 0 }; NH buf = 0, mem = 0; void *m = 0;
            vkCreateBuffer(dev, &bi, 0, &buf); MemReq mr; vkGetBufferMemoryRequirements(dev, buf, &mr);
            if (!(mr.typeBits >> t & 1)) { vkDestroyBuffer(dev, buf, 0); printf("  type %u %2llu MB: not allowed for buffers\n", t, (unsigned long long)(sizes[s] >> 20)); break; }
            AllocInfo ai = { 5, 0, mr.size, t };
            int ra = vkAllocateMemory(dev, &ai, 0, &mem), rb = 99, rm = 99;
            if (!ra) rb = vkBindBufferMemory(dev, buf, mem, 0);
            if (!ra && !rb && hv) { rm = vkMapMemory(dev, mem, 0, sizes[s], 0, &m); if (!rm) { ((volatile uint32_t *)m)[0] = 0x1234; vkUnmapMemory(dev, mem); } }
            printf("  type %u %2llu MB: alloc %d bind %s map %s\n", t, (unsigned long long)(sizes[s] >> 20), ra,
                   rb == 99 ? "-" : (rb ? "FAIL" : "0"), rm == 99 ? "-" : (rm ? "FAIL" : "0"));
            if (rb != 99 && rb) printf("    bind result %d\n", rb);
            if (rm != 99 && rm) printf("    map result %d\n", rm);
            vkDestroyBuffer(dev, buf, 0); if (mem) vkFreeMemory(dev, mem, 0);
        }
    }
    vkDestroyDevice(dev, 0); vkDestroyInstance(inst, 0);
    return 0;
}
