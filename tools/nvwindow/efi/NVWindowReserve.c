/*
 * NVWindowReserve.efi - OpenCore driver (UEFI boot-service driver) for the P15 NVIDIA test starter.
 *
 * Problem: every pmap_recycle_page "page is referenced" panic on this machine names a page of physical
 * 0x101300000-0x101340000. That is where the firmware loads systemd-boot (Arch build 262.1 is linked at ImageBase
 * 0x101300000, 45 pages). After macOS starts, those pages are ordinary free memory and get reused, and something
 * still maps them. OpenCore's UEFI>ReservedMemory cannot fence them: it runs AllocatePages(AllocateAddress), which
 * fails with Not Found because systemd-boot's image still occupies the pages while OpenCore runs.
 *
 * This driver, loaded by OpenCore after that point, makes the window EfiReservedMemoryType in the memory map macOS
 * receives, so macOS never uses those pages:
 *   1. AllocatePages(AllocateAddress, Reserved) over the whole window (works if nothing is there).
 *   2. Otherwise, if the window starts with a PE image linked at exactly this base (systemd-boot), FreePages its
 *      pages and at once AllocatePages them again as Reserved. The bytes stay as they are (systemd-boot keeps
 *      working if OpenCore ever returns to it, unless the firmware makes Reserved memory non-executable), then the
 *      remaining pages of the window are reserved where free.
 * The result goes to a volatile NVRAM variable (nothing is written to flash), readable in macOS with
 *   nvram 3F2B9C61-5D8E-4A7B-9C1E-2B6F0A4D7E11:NVWindowReserve
 * as 8 little-endian u64: magic "NVWR0001", step-1 status, image pages found, FreePages status, re-allocate
 * status, tail pages reserved, first tail error (0 = none), pages reserved in total. Status 0 = EFI_SUCCESS;
 * high bit set = EFI error; all ones = not tried.
 * Self-contained: no libraries, only RIP-relative references (no base relocations needed).
 */
typedef unsigned long long u64;
typedef unsigned int u32;
typedef unsigned short u16;
typedef unsigned char u8;

#define EFIAPI __attribute__((ms_abi))   /* the default for the UEFI target; explicit so tools/nvwindow/efi/test.c can call it */
typedef u64 (EFIAPI *AllocatePagesFn)(u32 Type, u32 MemoryType, u64 Pages, u64 *Memory);
typedef u64 (EFIAPI *FreePagesFn)(u64 Memory, u64 Pages);
typedef u64 (EFIAPI *SetVariableFn)(const u16 *Name, const void *Guid, u32 Attributes, u64 DataSize, const void *Data);

#ifndef WIN_BASE
#define WIN_BASE        0x101300000ULL
#endif
#define WIN_PAGES       64ULL
#define ST_RUNTIME      0x58   /* EFI_SYSTEM_TABLE.RuntimeServices */
#define ST_BOOT         0x60   /* EFI_SYSTEM_TABLE.BootServices */
#define BS_ALLOC_PAGES  0x28   /* EFI_BOOT_SERVICES.AllocatePages */
#define BS_FREE_PAGES   0x30   /* EFI_BOOT_SERVICES.FreePages */
#define RT_SET_VARIABLE 0x58   /* EFI_RUNTIME_SERVICES.SetVariable */
#define ALLOCATE_ADDRESS 2
#define RESERVED_TYPE    0     /* EfiReservedMemoryType */
#define VAR_BS_RT        0x6   /* BOOTSERVICE_ACCESS | RUNTIME_ACCESS, volatile */
#define NOT_TRIED        0xFFFFFFFFFFFFFFFFULL

static const u16 kName[] = { 'N','V','W','i','n','d','o','w','R','e','s','e','r','v','e', 0 };
/* 3F2B9C61-5D8E-4A7B-9C1E-2B6F0A4D7E11 in EFI_GUID byte order */
static const u8 kGuid[16] = { 0x61,0x9C,0x2B,0x3F, 0x8E,0x5D, 0x7B,0x4A, 0x9C,0x1E, 0x2B,0x6F,0x0A,0x4D,0x7E,0x11 };

static u64 rd(u64 a, int n)
{
    const volatile u8 *p = (const volatile u8 *)a;
    u64 v = 0;
    for (int i = n - 1; i >= 0; i--) v = (v << 8) | p[i];
    return v;
}

/* pages of a PE32+ image at WIN_BASE whose preferred ImageBase is WIN_BASE; 0 if there is none */
static u64 image_pages_at_window(void)
{
    if (rd(WIN_BASE, 2) != 0x5A4D) return 0;                         /* "MZ" */
    u64 pe = rd(WIN_BASE + 0x3C, 4);
    if (pe < 0x40 || pe > 0xE00) return 0;
    if (rd(WIN_BASE + pe, 4) != 0x4550) return 0;                    /* "PE\0\0" */
    u64 opt = WIN_BASE + pe + 24;
    if (rd(opt, 2) != 0x20B) return 0;                               /* PE32+ */
    if (rd(opt + 24, 8) != WIN_BASE) return 0;                       /* linked at this base */
    u64 pages = (rd(opt + 56, 4) + 0xFFF) >> 12;                     /* SizeOfImage */
    return (pages && pages <= WIN_PAGES) ? pages : 0;
}

EFIAPI u64 efi_main(void *ImageHandle, void *SystemTable)
{
    (void)ImageHandle;
    u8 *st = (u8 *)SystemTable;
    u8 *bs = *(u8 **)(st + ST_BOOT);
    u8 *rt = *(u8 **)(st + ST_RUNTIME);
    AllocatePagesFn AllocatePages = *(AllocatePagesFn *)(bs + BS_ALLOC_PAGES);
    FreePagesFn FreePages = *(FreePagesFn *)(bs + BS_FREE_PAGES);
    SetVariableFn SetVariable = *(SetVariableFn *)(rt + RT_SET_VARIABLE);

    volatile u64 rep[8];
    rep[0] = 0x313030305257564EULL;   /* "NVWR0001" */
    rep[1] = NOT_TRIED; rep[2] = 0; rep[3] = NOT_TRIED; rep[4] = NOT_TRIED; rep[5] = 0; rep[6] = NOT_TRIED; rep[7] = 0;

    u64 addr = WIN_BASE;
    rep[1] = AllocatePages(ALLOCATE_ADDRESS, RESERVED_TYPE, WIN_PAGES, &addr);
    if (rep[1] == 0) {
        rep[7] = WIN_PAGES;
    } else {
        u64 img = image_pages_at_window();
        rep[2] = img;
        if (img) {
            rep[3] = FreePages(WIN_BASE, img);
            if (rep[3] == 0) {
                addr = WIN_BASE;
                rep[4] = AllocatePages(ALLOCATE_ADDRESS, RESERVED_TYPE, img, &addr);
                if (rep[4] == 0) rep[7] = img;
            }
            if (img < WIN_PAGES) {
                /* the rest of the window, page by page: some pages may belong to someone else */
                u64 got = 0, first_err = 0;
                for (u64 i = img; i < WIN_PAGES; i++) {
                    addr = WIN_BASE + (i << 12);
                    u64 s = AllocatePages(ALLOCATE_ADDRESS, RESERVED_TYPE, 1, &addr);
                    if (s == 0) got++;
                    else if (!first_err) first_err = s;
                }
                rep[5] = got; rep[6] = first_err;
                rep[7] += got;
            }
        }
    }
    u64 copy[8];
    for (int i = 0; i < 8; i++) copy[i] = rep[i];
    SetVariable(kName, kGuid, VAR_BS_RT, sizeof copy, copy);
    return 0;
}
