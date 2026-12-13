// Vulkan smoke test for nullmoth's NVK build, no Vulkan SDK needed (the few structs used are declared here).
// Lists devices, then on each NVIDIA device: allocates two buffers, has the GPU fill one and copy it to the other,
// and checks the result from the CPU. No shaders involved.
// Build: clang -O1 tools/nullmoth/vkprobe.c -o build/nullmoth/vkprobe
// Run:   VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json build/nullmoth/vkprobe
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void *H;          // dispatchable handle
typedef uint64_t NH;      // non-dispatchable handle
typedef struct { uint32_t sType; const void *pNext; const char *name; uint32_t appVer; const char *engine; uint32_t engVer; uint32_t api; } AppInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; const AppInfo *app; uint32_t nLayers; const char *const *layers; uint32_t nExt; const char *const *ext; } InstInfo;
typedef struct { uint32_t flags, count, tsBits, gran[3]; } QFam;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, family, count; const float *prio; } QInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, nQ; const QInfo *q; uint32_t nLayers; const char *const *layers; uint32_t nExt; const char *const *ext; const void *features; } DevInfo;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; uint64_t size; uint32_t usage, sharing, nFam; const uint32_t *fams; } BufInfo;
typedef struct { uint64_t size, align; uint32_t typeBits; } MemReq;
typedef struct { uint32_t sType; const void *pNext; uint64_t size; uint32_t typeIndex; } AllocInfo;
typedef struct { uint32_t nTypes; struct { uint32_t flags, heap; } types[32]; uint32_t nHeaps; struct { uint64_t size; uint32_t flags; } heaps[16]; } MemProps;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags, family; } PoolInfo;
typedef struct { uint32_t sType; const void *pNext; NH pool; uint32_t level, count; } CbAlloc;
typedef struct { uint32_t sType; const void *pNext; uint32_t flags; const void *inh; } CbBegin;
typedef struct { uint64_t src, dst, size; } Region;
typedef struct { uint32_t sType; const void *pNext; uint32_t nWait; const NH *wait; const uint32_t *stages; uint32_t nCb; const H *cbs; uint32_t nSig; const NH *sig; } Submit;

static void *lib;
#define F(ret, name, ...) ret (*name)(__VA_ARGS__) = (ret (*)(__VA_ARGS__))dlsym(lib, #name); if (!name) { printf("missing %s\n", #name); return 2; }

int main(void) {
    const char *path = getenv("VKPROBE_LOADER"); if (!path) path = "/Library/GPUBundles/nvmtl/libvulkan.1.dylib";
    lib = dlopen(path, RTLD_NOW); if (!lib) { printf("cannot load %s: %s\n", path, dlerror()); return 2; }
    F(int, vkCreateInstance, const InstInfo *, const void *, H *)
    F(int, vkEnumeratePhysicalDevices, H, uint32_t *, H *)
    F(void, vkGetPhysicalDeviceProperties, H, void *)
    F(void, vkGetPhysicalDeviceMemoryProperties, H, MemProps *)
    F(void, vkGetPhysicalDeviceQueueFamilyProperties, H, uint32_t *, QFam *)
    F(int, vkCreateDevice, H, const DevInfo *, const void *, H *)
    F(void, vkGetDeviceQueue, H, uint32_t, uint32_t, H *)
    F(int, vkCreateBuffer, H, const BufInfo *, const void *, NH *)
    F(void, vkGetBufferMemoryRequirements, H, NH, MemReq *)
    F(int, vkAllocateMemory, H, const AllocInfo *, const void *, NH *)
    F(int, vkBindBufferMemory, H, NH, NH, uint64_t)
    F(int, vkMapMemory, H, NH, uint64_t, uint64_t, uint32_t, void **)
    F(void, vkUnmapMemory, H, NH)
    F(void, vkFreeMemory, H, NH, const void *)
    F(void, vkDestroyBuffer, H, NH, const void *)
    F(int, vkCreateCommandPool, H, const PoolInfo *, const void *, NH *)
    F(int, vkAllocateCommandBuffers, H, const CbAlloc *, H *)
    F(int, vkBeginCommandBuffer, H, const CbBegin *)
    F(void, vkCmdFillBuffer, H, NH, uint64_t, uint64_t, uint32_t)
    F(void, vkCmdCopyBuffer, H, NH, NH, uint32_t, const Region *)
    F(int, vkEndCommandBuffer, H)
    F(int, vkQueueSubmit, H, uint32_t, const Submit *, NH)
    F(int, vkQueueWaitIdle, H)
    F(int, vkDeviceWaitIdle, H)
    F(void, vkDestroyDevice, H, const void *)
    F(void, vkDestroyInstance, H, const void *)

    AppInfo app = { 0, 0, "vkprobe", 1, "none", 1, (1u << 22) | (3u << 12) };            // API 1.3
    InstInfo ii = { 1, 0, 0, &app, 0, 0, 0, 0 };
    H inst = 0; int r = vkCreateInstance(&ii, 0, &inst);
    if (r) { printf("vkCreateInstance failed: %d\n", r); return 1; }
    uint32_t n = 8; H pds[8]; r = vkEnumeratePhysicalDevices(inst, &n, pds);
    printf("Vulkan physical devices: %u (result %d)\n", n, r);
    int bad = 0;
    for (uint32_t i = 0; i < n; i++) {
        uint8_t *p = calloc(1, 4096); vkGetPhysicalDeviceProperties(pds[i], p);
        uint32_t api = *(uint32_t *)p, vendor = *(uint32_t *)(p + 8), devid = *(uint32_t *)(p + 12), type = *(uint32_t *)(p + 16);
        printf("- %s  vendor 0x%04x device 0x%04x type %u  Vulkan %u.%u.%u\n", (char *)p + 20, vendor, devid, type, api >> 22, (api >> 12) & 0x3ff, api & 0xfff);
        MemProps mp; memset(&mp, 0, sizeof mp); vkGetPhysicalDeviceMemoryProperties(pds[i], &mp);
        for (uint32_t h = 0; h < mp.nHeaps; h++) printf("  heap %u: %llu MB%s\n", h, (unsigned long long)(mp.heaps[h].size >> 20), (mp.heaps[h].flags & 1) ? " (device local)" : "");
        if (vendor != 0x10de) continue;
        uint32_t nq = 16; QFam qf[16]; vkGetPhysicalDeviceQueueFamilyProperties(pds[i], &nq, qf);
        uint32_t fam = 0; for (uint32_t q = 0; q < nq; q++) { printf("  queue family %u: flags 0x%x x%u\n", q, qf[q].flags, qf[q].count); }
        float prio = 1; QInfo qi = { 2, 0, 0, fam, 1, &prio }; DevInfo di = { 3, 0, 0, 1, &qi, 0, 0, 0, 0, 0 };
        H dev = 0; r = vkCreateDevice(pds[i], &di, 0, &dev);
        if (r) { printf("  FAIL: vkCreateDevice %d\n", r); bad++; continue; }
        printf("  device created\n");
        H queue = 0; vkGetDeviceQueue(dev, fam, 0, &queue);
        const uint64_t SZ = 16u << 20; NH buf[2], mem[2]; void *map[2] = { 0, 0 }; int ok = 1;
        for (int b = 0; b < 2 && ok; b++) {
            BufInfo bi = { 12, 0, 0, SZ, 0x1 | 0x2, 0, 0, 0 };                              // TRANSFER_SRC | TRANSFER_DST
            if ((r = vkCreateBuffer(dev, &bi, 0, &buf[b]))) { printf("  FAIL: vkCreateBuffer %d\n", r); ok = 0; break; }
            MemReq mr; vkGetBufferMemoryRequirements(dev, buf[b], &mr);
            // HOST_VISIBLE|COHERENT, system RAM first (no DEVICE_LOCAL), like the NVMTL plugin's memtype(). The DEVICE_LOCAL
            // host-visible type is the BAR1 heap (256 MB on the P15); with a monitor on the T2000 WindowServer fills BAR1 and
            // ~12 MB is left, so 16 MB maps there fail (HANDOFF 2026-12-05 22:12). That heap is checked separately below.
            int ti = -1;
            for (uint32_t t = 0; t < mp.nTypes && ti < 0; t++) if ((mr.typeBits >> t & 1) && (mp.types[t].flags & 0x7) == 0x6) ti = (int)t;
            for (uint32_t t = 0; t < mp.nTypes && ti < 0; t++) if ((mr.typeBits >> t & 1) && (mp.types[t].flags & 0x6) == 0x6) ti = (int)t;
            if (ti < 0) { printf("  FAIL: no host-visible memory type\n"); ok = 0; break; }
            if (!b) printf("  test buffers: memory type %d (heap %u, flags 0x%x)\n", ti, mp.types[ti].heap, mp.types[ti].flags);
            AllocInfo ai = { 5, 0, mr.size, (uint32_t)ti };
            if ((r = vkAllocateMemory(dev, &ai, 0, &mem[b])) || (r = vkBindBufferMemory(dev, buf[b], mem[b], 0)) || (r = vkMapMemory(dev, mem[b], 0, SZ, 0, &map[b]))) { printf("  FAIL: memory %d\n", r); ok = 0; break; }
            memset(map[b], b ? 0x11 : 0x22, SZ);
        }
        if (ok) {
            PoolInfo pi = { 39, 0, 0, fam }; NH pool = 0; H cb = 0;
            r = vkCreateCommandPool(dev, &pi, 0, &pool);
            CbAlloc ca = { 40, 0, pool, 0, 1 }; if (!r) r = vkAllocateCommandBuffers(dev, &ca, &cb);
            CbBegin bg = { 42, 0, 0, 0 }; if (!r) r = vkBeginCommandBuffer(cb, &bg);
            if (!r) { vkCmdFillBuffer(cb, buf[0], 0, SZ, 0xC0FFEE42u); Region rg = { 0, 0, SZ }; vkCmdCopyBuffer(cb, buf[0], buf[1], 1, &rg); r = vkEndCommandBuffer(cb); }
            Submit sb = { 4, 0, 0, 0, 0, 1, &cb, 0, 0 }; if (!r) r = vkQueueSubmit(queue, 1, &sb, 0);
            if (!r) r = vkQueueWaitIdle(queue);
            if (r) { printf("  FAIL: command submission %d\n", r); bad++; }
            else {
                uint64_t wrong = 0; uint32_t *w = map[1]; for (uint64_t k = 0; k < SZ / 4; k++) if (w[k] != 0xC0FFEE42u) wrong++;
                printf("  GPU fill + copy of %llu MB: %s (first word 0x%08x)\n", (unsigned long long)(SZ >> 20), wrong ? "WRONG" : "OK", w[0]);
                if (wrong) { printf("  %llu of %llu words differ\n", (unsigned long long)wrong, (unsigned long long)(SZ / 4)); bad++; }
            }
        } else bad++;
        // Informational, not a failure: can a 1 MB buffer in the DEVICE_LOCAL|HOST_VISIBLE (BAR1) type be mapped?
        {
            BufInfo bi = { 12, 0, 0, 1u << 20, 0x1 | 0x2, 0, 0, 0 }; NH bb = 0, bm = 0; void *bp = 0; MemReq mr;
            if (!vkCreateBuffer(dev, &bi, 0, &bb)) {
                vkGetBufferMemoryRequirements(dev, bb, &mr);
                int bt = -1; for (uint32_t t = 0; t < mp.nTypes && bt < 0; t++) if ((mr.typeBits >> t & 1) && (mp.types[t].flags & 0x7) == 0x7) bt = (int)t;
                if (bt < 0) printf("  BAR heap: no DEVICE_LOCAL|HOST_VISIBLE type\n");
                else {
                    AllocInfo ai = { 5, 0, mr.size, (uint32_t)bt }; int rb;
                    if ((rb = vkAllocateMemory(dev, &ai, 0, &bm)) || (rb = vkBindBufferMemory(dev, bb, bm, 0)) || (rb = vkMapMemory(dev, bm, 0, 1u << 20, 0, &bp)))
                        printf("  BAR heap (type %d, heap %u) 1 MB map: refused %d (info only: BAR1 full, expected while the T2000 drives a monitor)\n", bt, mp.types[bt].heap, rb);
                    else { ((volatile uint32_t *)bp)[0] = 0x5a5a5a5a; vkUnmapMemory(dev, bm); printf("  BAR heap (type %d, heap %u) 1 MB map: OK\n", bt, mp.types[bt].heap); }
                    if (bm) vkFreeMemory(dev, bm, 0);
                }
                vkDestroyBuffer(dev, bb, 0);
            }
        }
        vkDeviceWaitIdle(dev); vkDestroyDevice(dev, 0); free(p);
    }
    vkDestroyInstance(inst, 0);
    return bad ? 1 : 0;
}
