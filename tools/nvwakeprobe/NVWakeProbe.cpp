// NVWakeProbe: Lilu plugin for the Lenovo P15 Gen 1 (Hackintosh, macOS 26.7.1 / 25G241), TEST STARTER only.
//
// Problem (2026-11-13 18:18, HANDOFF.md): wake from S3 with a display on the Quadro T2000 panics in
//   NVRM::gpuResume -> ... -> fbsrEnd_GM107 -> os_close_file -> IOFreePageable -> vm_object reap -> vm_page_free_list
//   "pmap_recycle_page: page 0x10131d000 is referenced".
// os_close_file (nullmoth kexts/NVRM/os-xnu2.cpp) frees the 4 MB pageable chunks of RM's "VRAM save file". XNU panics
// when a page it frees is unmanaged or still has an entry in pv_head_table, i.e. some pmap still maps that physical
// page. Object teardown does not disconnect such mappings, and nothing in nullmoth's or NVIDIA's code maps the save
// file, so the second mapping is foreign: made by physical address by something else. The panic says only which page.
//
// What this plugin does: it routes the kernel's IOFreePageable. For a free of exactly 4 MB that comes from
// com.nullmoth.NVRM it looks at every page of the chunk BEFORE the free: physical page (pmap_find_phys), managed bit
// (pmap_phys_attributes), and the page's pv_head_table entry. A page is clean when its only mapping is the chunk's
// own kernel address. Otherwise the page, every mapper (pmap + virtual address) and the time are recorded, and the
// chunk is NOT freed (4 MB of pageable kernel memory stays allocated), so the machine wakes instead of panicking and
// the record can be read: ioreg -rc NVWakeProbe, or tools/nvwakeprobe/status.sh (names the owning process).
//
// THIS IS A PROBE, NOT A FIX. A kept chunk hides the foreign mapping; whoever made it still reads or writes that page.
// It reads kernel tables without their locks (read-only). Layout assumptions (32-byte pv entry: queue 0x0, va 0x10,
// pmap 0x18; managed = bit 0) are checked at first use on a page of its own: if that check fails it does nothing.
// Boot-args: -nvwpoff (do nothing), -nvwpdbg, -nvwpbeta, nvwpall=1 (inspect every 4 MB pageable free, any caller).

#include <Headers/plugin_start.hpp>
#include <Headers/kern_api.hpp>
#include <Headers/kern_util.hpp>
#include <Headers/kern_version.hpp>
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSBoolean.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSArray.h>
#include <libkern/c++/OSString.h>
#include <libkern/OSAtomic.h>
#include <mach/mach_time.h>
#include <pexpert/pexpert.h>

static constexpr uint64_t kChunk = 4ull << 20;              // NV_XNU_TMPF_CHUNK
static constexpr uint64_t kKernelLow = 0xffffff8000000000ull;
// nullmoth's own "panic window" (os-xnu2.cpp kNvWinLo/kNvWinHi): the 18:18 panic page lies inside it.
static constexpr uint64_t kWinLo = 0x101300000ull >> 12, kWinHi = 0x101340000ull >> 12;

struct PvEntry { uint64_t next, prev, va, pmap; };           // pv_rooted_entry; a hashed entry starts the same way
struct KextSummaryHeader { uint32_t version, entrySize, count, reserved; };
struct KextSummary { char name[64]; uint8_t uuid[16]; uint64_t address, size; };

static mach_vm_address_t orgIOFreePageable;
static PvEntry **gPvHead; static uint8_t **gAttr; static uint32_t *gLastManaged; static void **gKernelPmap;
static KextSummaryHeader **gSummaries;
static uint32_t (*fPmapFindPhys)(void *pmap, uint64_t va);
static void *(*fProcFind)(int pid); static int (*fProcRele)(void *p); static void *(*fProcTask)(void *p);
static void *(*fTaskPmap)(void *task); static void (*fProcName)(int pid, char *buf, int size);

static bool gRouted, gAllCallers;
static volatile SInt32 gState;          // 0 = self-test not run, 1 = ok, 2 = refused
static const char *gStateText = "self-test not run yet (no 4 MB pageable free seen)";
static uint64_t gNvrmLo, gNvrmHi;

static volatile SInt64 gFrees, gChunks, gPages, gClean, gNotResident, gForeign, gUnmanaged, gKept, gInWindow;
static uint64_t gPpnMin = ~0ull, gPpnMax;

static constexpr unsigned kMaxMappers = 6, kMaxEvents = 96;
struct Event { uint64_t ms, phys, chunkVa; uint32_t kind, mappers; uint64_t pmap[kMaxMappers], va[kMaxMappers]; };
enum : uint32_t { kForeign = 1, kUnmanaged = 2, kAboveLast = 3 };
static Event gEvents[kMaxEvents]; static volatile SInt32 gEventCount;

static inline bool kptr(uint64_t p) { return p >= kKernelLow && !(p & 7); }

static void record(uint32_t kind, uint64_t ppn, uint64_t va, const PvEntry *head) {
	SInt32 i = OSIncrementAtomic(&gEventCount);
	if (i >= static_cast<SInt32>(kMaxEvents)) return;
	Event &e = gEvents[i];
	uint64_t ns = 0; absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
	e.ms = ns / 1000000; e.phys = ppn << 12; e.chunkVa = va; e.kind = kind; e.mappers = 0;
	if (!head) return;
	e.pmap[0] = head->pmap; e.va[0] = head->va & ~0xfffull; e.mappers = 1;
	// further mappers hang off the rooted entry's queue; each starts with the same {next, prev, va, pmap}
	uint64_t n = head->next;
	for (unsigned k = 0; k < 64 && n != reinterpret_cast<uint64_t>(head) && kptr(n); k++) {
		const PvEntry *h = reinterpret_cast<const PvEntry *>(n);
		if (e.mappers < kMaxMappers) { e.pmap[e.mappers] = h->pmap; e.va[e.mappers] = h->va & ~0xfffull; e.mappers++; }
		n = h->next;
	}
}

// A page of our own must read as: managed, mapped once, by the kernel pmap, at its own address.
static void wrapIOFreePageable(void *address, vm_size_t size);
static bool selfTest() {
	if (!gPvHead || !gAttr || !gLastManaged || !gKernelPmap || !fPmapFindPhys) { gStateText = "REFUSED: kernel symbols missing"; return false; }
	PvEntry *pv = *gPvHead; uint8_t *attr = *gAttr; void *kp = *gKernelPmap; uint32_t last = *gLastManaged;
	if (!kptr(reinterpret_cast<uint64_t>(pv)) || reinterpret_cast<uint64_t>(attr) < kKernelLow || !kptr(reinterpret_cast<uint64_t>(kp)) || !last) {
		gStateText = "REFUSED: table pointers implausible"; return false;
	}
	void *page = IOMallocPageable(PAGE_SIZE, PAGE_SIZE);
	if (!page) { gStateText = "REFUSED: no test page"; return false; }
	*static_cast<volatile uint8_t *>(page) = 0x5a;
	uint64_t va = reinterpret_cast<uint64_t>(page);
	uint32_t ppn = fPmapFindPhys(kp, va);
	bool ok = ppn && ppn <= last && (attr[ppn] & 1) && pv[ppn].pmap == reinterpret_cast<uint64_t>(kp) &&
	          (pv[ppn].va & ~0xfffull) == va && pv[ppn].next == reinterpret_cast<uint64_t>(&pv[ppn]);
	FunctionCast(wrapIOFreePageable, orgIOFreePageable)(page, PAGE_SIZE);
	gStateText = ok ? "ok (own page: managed, one mapper, kernel pmap, own address)"
	                : "REFUSED: own page does not read as expected (table layout differs on this kernel)";
	return ok;
}

static void findNvrm() {
	if (gNvrmHi || !gSummaries || !*gSummaries) return;
	const KextSummaryHeader *h = *gSummaries;
	if (h->entrySize < sizeof(KextSummary) || h->count > 4096) return;
	const uint8_t *p = reinterpret_cast<const uint8_t *>(h + 1);
	for (uint32_t i = 0; i < h->count; i++, p += h->entrySize) {
		const KextSummary *s = reinterpret_cast<const KextSummary *>(p);
		if (!strncmp(s->name, "com.nullmoth.NVRM", sizeof s->name)) { gNvrmLo = s->address; gNvrmHi = s->address + s->size; return; }
	}
}

// true = every page is clean, free the chunk; false = keep it
static bool inspect(uint64_t base) {
	PvEntry *pv = *gPvHead; uint8_t *attr = *gAttr; uint64_t kp = reinterpret_cast<uint64_t>(*gKernelPmap); uint32_t last = *gLastManaged;
	bool clean = true; unsigned logged = 0;
	OSIncrementAtomic64(&gChunks);
	for (uint64_t va = base; va < base + kChunk; va += PAGE_SIZE) {
		// make the page resident and mapped, so the pmap can tell us which physical page it is (a page that was
		// never written becomes a zero page for a moment)
		(void)*reinterpret_cast<volatile uint8_t *>(va);
		uint32_t ppn = fPmapFindPhys(reinterpret_cast<void *>(kp), va);
		if (!ppn) { OSIncrementAtomic64(&gNotResident); continue; }
		OSIncrementAtomic64(&gPages);
		if (ppn < gPpnMin) gPpnMin = ppn;
		if (ppn > gPpnMax) gPpnMax = ppn;
		if (ppn >= kWinLo && ppn < kWinHi) OSIncrementAtomic64(&gInWindow);
		if (ppn > last) { record(kAboveLast, ppn, va, nullptr); OSIncrementAtomic64(&gUnmanaged); clean = false; continue; }
		if (!(attr[ppn] & 1)) { record(kUnmanaged, ppn, va, nullptr); OSIncrementAtomic64(&gUnmanaged); clean = false; continue; }
		const PvEntry *h = &pv[ppn];
		if (h->pmap == kp && (h->va & ~0xfffull) == va && h->next == reinterpret_cast<uint64_t>(h)) { OSIncrementAtomic64(&gClean); continue; }
		record(kForeign, ppn, va, h);
		OSIncrementAtomic64(&gForeign); clean = false;
		if (logged++ < 8)
			IOLog("NVWakeProbe: page 0x%llx of the VRAM save file (kernel va 0x%llx) has another mapper: pmap 0x%llx va 0x%llx%s\n",
			      static_cast<uint64_t>(ppn) << 12, va, h->pmap, h->va & ~0xfffull,
			      h->next == reinterpret_cast<uint64_t>(h) ? "" : " (and more)");
	}
	if (!clean) {
		OSIncrementAtomic64(&gKept);
		IOLog("NVWakeProbe: chunk 0x%llx NOT freed (XNU would panic in pmap_recycle_page); see ioreg -rc NVWakeProbe\n", base);
	}
	return clean;
}

static void wrapIOFreePageable(void *address, vm_size_t size) {
	if (size == kChunk && address && gState != 2) {
		OSIncrementAtomic64(&gFrees);
		if (gState == 0) { bool ok = selfTest(); OSCompareAndSwap(0, ok ? 1 : 2, &gState); }
		findNvrm();
		uint64_t ra = reinterpret_cast<uint64_t>(__builtin_return_address(0));
		bool ours = gAllCallers || !gNvrmHi || (ra >= gNvrmLo && ra < gNvrmHi);
		if (gState == 1 && ours && !inspect(reinterpret_cast<uint64_t>(address)))
			return;
	}
	FunctionCast(wrapIOFreePageable, orgIOFreePageable)(address, size);
}

static void processKernel(void *, KernelPatcher &patcher) {
	auto sym = [&](const char *n) { auto a = patcher.solveSymbol(KernelPatcher::KernelID, n); patcher.clearError(); return a; };
	gPvHead = reinterpret_cast<PvEntry **>(sym("_pv_head_table"));
	gAttr = reinterpret_cast<uint8_t **>(sym("_pmap_phys_attributes"));
	gLastManaged = reinterpret_cast<uint32_t *>(sym("_last_managed_page"));
	gKernelPmap = reinterpret_cast<void **>(sym("_kernel_pmap"));
	gSummaries = reinterpret_cast<KextSummaryHeader **>(sym("_gLoadedKextSummaries"));
	fPmapFindPhys = reinterpret_cast<decltype(fPmapFindPhys)>(sym("_pmap_find_phys"));
	fProcFind = reinterpret_cast<decltype(fProcFind)>(sym("_proc_find"));
	fProcRele = reinterpret_cast<decltype(fProcRele)>(sym("_proc_rele"));
	fProcTask = reinterpret_cast<decltype(fProcTask)>(sym("_proc_task"));
	fTaskPmap = reinterpret_cast<decltype(fTaskPmap)>(sym("_get_task_pmap"));
	fProcName = reinterpret_cast<decltype(fProcName)>(sym("_proc_name"));
	if (!gPvHead || !gAttr || !gLastManaged || !gKernelPmap || !fPmapFindPhys) {
		SYSLOG("nvwp", "kernel symbols not found (pv %d attr %d last %d kpmap %d find %d): nothing patched",
		       gPvHead != nullptr, gAttr != nullptr, gLastManaged != nullptr, gKernelPmap != nullptr, fPmapFindPhys != nullptr);
		gStateText = "REFUSED: kernel symbols missing";
		return;
	}
	KernelPatcher::RouteRequest requests[] { {"_IOFreePageable", wrapIOFreePageable, orgIOFreePageable} };
	if (patcher.routeMultiple(KernelPatcher::KernelID, requests)) {
		gRouted = true;
		SYSLOG("nvwp", "routed IOFreePageable: 4 MB chunks freed by com.nullmoth.NVRM are checked page by page before the free");
	} else {
		SYSLOG("nvwp", "routing IOFreePageable failed (patcher error %d): nothing patched", patcher.getError());
		patcher.clearError();
	}
}

static const char *bootargOff[] {"-nvwpoff"};
static const char *bootargDebug[] {"-nvwpdbg"};
static const char *bootargBeta[] {"-nvwpbeta"};

PluginConfiguration ADDPR(config) {
	xStringify(PRODUCT_NAME),
	parseModuleVersion(xStringify(MODULE_VERSION)),
	LiluAPI::AllowNormal,
	bootargOff, arrsize(bootargOff),
	bootargDebug, arrsize(bootargDebug),
	bootargBeta, arrsize(bootargBeta),
	KernelVersion::Tahoe,
	KernelVersion::Tahoe,
	[]() {
		uint32_t v = 0;
		if (PE_parse_boot_argn("nvwpall", &v, sizeof(v)) && v) gAllCallers = true;
		lilu.onPatcherLoadForce(processKernel);
	}
};

class EXPORT NVWakeProbe : public IOService {
	OSDeclareDefaultStructors(NVWakeProbe)
public:
	IOService *probe(IOService *provider, SInt32 *score) override;
	bool start(IOService *provider) override;
	bool serializeProperties(OSSerialize *s) const override;
};

OSDefineMetaClassAndStructors(NVWakeProbe, IOService)

IOService *NVWakeProbe::probe(IOService *provider, SInt32 *score) {
	setProperty("VersionInfo", kextVersion);
	auto service = IOService::probe(provider, score);
	return ADDPR(startSuccess) ? service : nullptr;
}

bool NVWakeProbe::start(IOService *provider) {
	if (!IOService::start(provider))
		return false;
	registerService();
	return ADDPR(startSuccess);
}

// Which process owns this pmap? Thread context only (ioreg), never on the wake path.
static int pmapOwner(uint64_t pm, char *name, int cap) {
	name[0] = 0;
	if (!fProcFind || !fProcRele || !fProcTask || !fTaskPmap) return -1;
	for (int pid = 1; pid < 100000; pid++) {
		void *p = fProcFind(pid);
		if (!p) continue;
		void *task = fProcTask(p);
		bool hit = task && reinterpret_cast<uint64_t>(fTaskPmap(task)) == pm;
		fProcRele(p);
		if (hit) { if (fProcName) fProcName(pid, name, cap); return pid; }
	}
	return -1;
}

bool NVWakeProbe::serializeProperties(OSSerialize *s) const {
	auto self = const_cast<NVWakeProbe *>(this);
	self->setProperty("Routed", gRouted ? kOSBooleanTrue : kOSBooleanFalse);
	self->setProperty("SelfTest", gStateText);
	self->setProperty("AllCallers", gAllCallers ? kOSBooleanTrue : kOSBooleanFalse);
	self->setProperty("NVRMRangeStart", gNvrmLo, 64);
	self->setProperty("NVRMRangeEnd", gNvrmHi, 64);
	self->setProperty("Frees4MBSeen", static_cast<uint64_t>(gFrees), 64);
	self->setProperty("ChunksInspected", static_cast<uint64_t>(gChunks), 64);
	self->setProperty("PagesInspected", static_cast<uint64_t>(gPages), 64);
	self->setProperty("PagesClean", static_cast<uint64_t>(gClean), 64);
	self->setProperty("PagesNotResident", static_cast<uint64_t>(gNotResident), 64);
	self->setProperty("PagesWithForeignMapper", static_cast<uint64_t>(gForeign), 64);
	self->setProperty("PagesUnmanaged", static_cast<uint64_t>(gUnmanaged), 64);
	self->setProperty("PagesInUpstreamWindow", static_cast<uint64_t>(gInWindow), 64);
	self->setProperty("ChunksKept", static_cast<uint64_t>(gKept), 64);
	self->setProperty("LowestPhysicalPage", gPpnMin == ~0ull ? 0 : gPpnMin << 12, 64);
	self->setProperty("HighestPhysicalPage", gPpnMax << 12, 64);
	SInt32 n = gEventCount; if (n > static_cast<SInt32>(kMaxEvents)) n = kMaxEvents;
	self->setProperty("EventCount", static_cast<uint64_t>(gEventCount), 32);
	if (n > 0) {
		const uint64_t kp = gKernelPmap ? reinterpret_cast<uint64_t>(*gKernelPmap) : 0;
		// one process lookup per distinct pmap
		uint64_t seen[8] {}; int seenPid[8] {}; char seenName[8][24] {}; unsigned nSeen = 0;
		OSArray *a = OSArray::withCapacity(static_cast<unsigned>(n));
		for (SInt32 i = 0; a && i < n; i++) {
			const Event &e = gEvents[i];
			char line[512]; int w;
			w = snprintf(line, sizeof line, "t=%llu.%03llus page 0x%llx chunk-va 0x%llx %s",
			             e.ms / 1000, e.ms % 1000, e.phys, e.chunkVa,
			             e.kind == kForeign ? "mappers:" : e.kind == kUnmanaged ? "UNMANAGED (no mapping needed to panic)" : "ABOVE last_managed_page");
			for (uint32_t k = 0; k < e.mappers && w > 0 && w < static_cast<int>(sizeof line) - 80; k++) {
				if (e.pmap[k] == kp) {
					w += snprintf(line + w, sizeof line - static_cast<size_t>(w), " kernel@0x%llx%s", e.va[k], e.va[k] == e.chunkVa ? "(the chunk itself)" : "");
					continue;
				}
				unsigned j = 0;
				while (j < nSeen && seen[j] != e.pmap[k]) j++;
				if (j == nSeen && nSeen < 8) { seen[j] = e.pmap[k]; seenPid[j] = pmapOwner(e.pmap[k], seenName[j], sizeof seenName[j]); nSeen++; }
				if (j < nSeen && seenPid[j] > 0)
					w += snprintf(line + w, sizeof line - static_cast<size_t>(w), " pid %d (%s)@0x%llx", seenPid[j], seenName[j], e.va[k]);
				else
					w += snprintf(line + w, sizeof line - static_cast<size_t>(w), " pmap 0x%llx (no live process)@0x%llx", e.pmap[k], e.va[k]);
			}
			if (OSString *str = OSString::withCString(line)) { a->setObject(str); str->release(); }
		}
		if (a) { self->setProperty("Events", a); a->release(); }
	}
	return IOService::serializeProperties(s);
}
