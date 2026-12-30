// vtinject.c: a DYLD_INSERT_LIBRARIES library for test runs of Relaydesk (tools/nvdec264, 2026-12-18). It changes only
// the process it is inserted into; nothing is installed.
//   NVDEC264_DYLIB=<lib>     register that H.264 decoder library in the process (VTRegisterVideoDecoderWithInfo, rating
//                            NVDEC264_RATING or 1500, above nullmoth's own 1000 and libnvencvt's 1100), so VideoToolbox
//                            picks it for hardware H.264 decoding.
//   NVDEC264_RECORD=<file>   record the H.264 samples the app decodes (AVCC1 format, see vtharness.m), up to
//                            NVDEC264_RECORD_FRAMES (default 900) samples, for replay in vtharness.
// What it did goes to stderr and to NVDEC264_LOG (if set).
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static FILE *g_log;
static void say(const char *fmt, const char *a, long b)
{
    fprintf(stderr, "vtinject: "); fprintf(stderr, fmt, a, b); fprintf(stderr, "\n");
    if (g_log) { fprintf(g_log, fmt, a, b); fprintf(g_log, "\n"); fflush(g_log); }
}

__attribute__((constructor)) static void vtinject_init(void)
{
    unsetenv("DYLD_INSERT_LIBRARIES");   // not into the app's children (ssh)
    const char *lp = getenv("NVDEC264_LOG");
    if (lp) g_log = fopen(lp, "a");
    const char *lib = getenv("NVDEC264_DYLIB");
    if (!lib) return;
    void *h = dlopen(lib, RTLD_NOW | RTLD_LOCAL);
    if (!h) { say("dlopen %s failed: %ld", dlerror(), 0); return; }
    void *fac = dlsym(h, "NVDecH264_CreateInstance");
    typedef int32_t (*RegFn)(uint32_t, CFDictionaryRef, void *);
    RegFn reg = (RegFn)dlsym(RTLD_DEFAULT, "VTRegisterVideoDecoderWithInfo");
    if (!fac || !reg) { say("%s: no NVDecH264_CreateInstance or no VTRegisterVideoDecoderWithInfo (%ld)", lib, 0); return; }
    const char *rs = getenv("NVDEC264_RATING");
    int rating = rs ? atoi(rs) : 1500;
    CFNumberRef rn = CFNumberCreate(NULL, kCFNumberIntType, &rating);
    const void *k[] = { CFSTR("CMClassImplementationID"), CFSTR("VTRating"), CFSTR("VTIsHardwareAccelerated") };
    const void *v[] = { CFSTR("local.nvdec264.test"), rn, kCFBooleanTrue };
    CFDictionaryRef info = CFDictionaryCreate(NULL, k, v, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    int32_t st = reg('avc1', info, fac);
    CFRelease(info); CFRelease(rn);
    say("registered H.264 decoder %s -> %ld", lib, st);
}

// ---- recording
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static FILE *g_rec; static int g_recDone, g_recN, g_recMax = 900;
static CMFormatDescriptionRef g_recFmt;

static void record(CMSampleBufferRef sb)
{
    static int checked; static const char *path;
    if (!checked) { checked = 1; path = getenv("NVDEC264_RECORD"); const char *m = getenv("NVDEC264_RECORD_FRAMES"); if (m) g_recMax = atoi(m); }
    if (!path || g_recDone || !sb) return;
    pthread_mutex_lock(&g_mu);
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (fd && CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_H264) {
        if (!g_rec) {
            size_t n = 0; int nal = 4;
            if (!CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, NULL, NULL, &n, &nal) && (g_rec = fopen(path, "wb"))) {
                fwrite("AVCC1\0\0\0", 1, 8, g_rec); uint32_t v32 = (uint32_t)nal; fwrite(&v32, 4, 1, g_rec);
                v32 = (uint32_t)n; fwrite(&v32, 4, 1, g_rec);
                for (size_t i = 0; i < n; i++) { const uint8_t *p; size_t l;
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, i, &p, &l, NULL, NULL);
                    uint32_t ll = (uint32_t)l; fwrite(&ll, 4, 1, g_rec); fwrite(p, 1, l, g_rec); }
                g_recFmt = (CMFormatDescriptionRef)CFRetain(fd);
                say("recording to %s (%ld parameter sets)", path, (long)n);
            }
        }
        if (g_rec && !CMFormatDescriptionEqual(fd, g_recFmt)) { g_recDone = 1; say("format changed: recording stopped at %s, %ld samples", path, g_recN); }
        else if (g_rec) {
            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
            size_t len = bb ? CMBlockBufferGetDataLength(bb) : 0;
            void *buf = len ? malloc(len) : NULL;
            if (buf && !CMBlockBufferCopyDataBytes(bb, 0, len, buf)) { uint32_t l32 = (uint32_t)len; fwrite(&l32, 4, 1, g_rec); fwrite(buf, 1, len, g_rec); g_recN++; }
            free(buf);
            if (g_recN >= g_recMax) { fclose(g_rec); g_rec = NULL; g_recDone = 1; say("recorded %s: %ld samples", path, g_recN); }
        }
    }
    pthread_mutex_unlock(&g_mu);
}

static OSStatus my_DecodeFrame(VTDecompressionSessionRef s, CMSampleBufferRef sb, VTDecodeFrameFlags f, void *r, VTDecodeInfoFlags *o)
{ record(sb); return VTDecompressionSessionDecodeFrame(s, sb, f, r, o); }
static OSStatus my_DecodeFrameWithOutputHandler(VTDecompressionSessionRef s, CMSampleBufferRef sb, VTDecodeFrameFlags f,
                                                VTDecodeInfoFlags *o, VTDecompressionOutputHandler h)
{ record(sb); return VTDecompressionSessionDecodeFrameWithOutputHandler(s, sb, f, o, h); }

__attribute__((used, section("__DATA,__interpose"))) static struct { const void *repl, *orig; } g_interpose[] = {
    { (const void *)my_DecodeFrame, (const void *)VTDecompressionSessionDecodeFrame },
    { (const void *)my_DecodeFrameWithOutputHandler, (const void *)VTDecompressionSessionDecodeFrameWithOutputHandler },
};
