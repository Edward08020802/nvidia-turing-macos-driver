// vtharness.m: decode an H.264 stream through VideoToolbox with a chosen decoder, for A/B tests of
// libnvdec_h264_t2d.dylib builds (tools/nvdec264, 2026-12-18). Nothing is installed or registered system-wide: a decoder
// library given with --decoder is registered in this process only (VTRegisterVideoDecoderWithInfo, rating 5000).
//
//   vtharness --make OUT.avcc [--size WxH] [--frames N]       encode a synthetic desktop-like stream (Apple's SW encoder)
//   vtharness --in IN.avcc (--decoder LIB.dylib | --software | --any) [--hashes OUT.txt] [--dump i,j,.. --dumpdir DIR]
//             [--perf] [--fps 60] [--png]
//   vtharness --psnr A.nv12 B.nv12 WxH                       compare two dumped NV12 frames
//
// IN.avcc (also what libvtinject.dylib records from Relaydesk): "AVCC1\0\0\0", u32 NAL length size, u32 n, n x (u32 len,
// parameter set), then per sample u32 len + the sample's AVCC bytes. --hashes writes one SHA-256 per decoded frame of the
// visible NV12 bytes (width x height luma, then the interleaved chroma), --perf prints decode ms and CPU ms a frame.
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>
#import <CoreImage/CoreImage.h>
#include <dlfcn.h>
#include <sys/resource.h>
#include <mach/mach_time.h>

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static double cpu_ms(void) { struct rusage r; getrusage(RUSAGE_SELF, &r);
    return (r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1e3 + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e3; }

// ---------------------------------------------------------------- stream file
typedef struct { NSMutableArray<NSData *> *ps; NSMutableArray<NSData *> *samples; uint32_t nalLen; NSData *backing; } Stream;

static BOOL read_stream(NSString *path, Stream *s)
{
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (d.length < 16 || memcmp(d.bytes, "AVCC1\0\0\0", 8)) { fprintf(stderr, "%s: not an AVCC1 file\n", path.UTF8String); return NO; }
    const uint8_t *p = d.bytes, *e = p + d.length; p += 8;
    s->nalLen = *(const uint32_t *)p; p += 4;
    uint32_t n = *(const uint32_t *)p; p += 4;
    s->ps = [NSMutableArray array]; s->samples = [NSMutableArray array];
    for (uint32_t i = 0; i < n; i++) { uint32_t l = *(const uint32_t *)p; p += 4; [s->ps addObject:[NSData dataWithBytes:p length:l]]; p += l; }
    while (p + 4 <= e) { uint32_t l = *(const uint32_t *)p; p += 4; if (p + l > e) break; [s->samples addObject:[NSData dataWithBytesNoCopy:(void *)p length:l freeWhenDone:NO]]; p += l; }
    s->backing = d;   // the samples point into it
    return YES;
}

// ---------------------------------------------------------------- synthetic stream (--make)
static void fill_frame(CVPixelBufferRef pb, int f, int W, int H)
{
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *Y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), *UV = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    uint32_t seed = 12345;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        int v;
        if (y < 40) v = 40 + (x * 3 + f) % 60;                                   // a "menu bar" gradient that scrolls
        else if (((x / 9) + (y / 15)) % 7 == 0 && (x % 9) < 6 && (y % 15) < 10) v = 30; // "text": dark glyph boxes
        else v = 220 - (y * 40) / H;                                              // light background
        int wx = (f * 7) % (W > 300 ? W - 300 : 1), wy = (f * 3) % (H > 200 ? H - 200 : 1);   // a moving "window"
        if (x >= wx && x < wx + 300 && y >= wy && y < wy + 200) { seed = seed * 1103515245 + 12345; v = 60 + ((x ^ y) & 63) + ((seed >> 16) & 15); }
        Y[y * ys + x] = (uint8_t)v;
    }
    for (int y = 0; y < H / 2; y++) for (int x = 0; x < W / 2; x++) {
        UV[y * uvs + 2 * x] = (uint8_t)(128 + ((x + f) % 32) - 16);
        UV[y * uvs + 2 * x + 1] = (uint8_t)(128 + (y % 24) - 12);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
}

static int make_stream(NSString *out, int W, int H, int frames)
{
    NSMutableData *file = [NSMutableData data];
    __block NSMutableData *body = [NSMutableData data];
    __block BOOL headerDone = NO;
    VTCompressionSessionRef cs = NULL;
    NSDictionary *spec = @{ (id)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @NO };
    OSStatus st = VTCompressionSessionCreate(NULL, W, H, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec, NULL, NULL, NULL, NULL, &cs);
    if (st) { fprintf(stderr, "VTCompressionSessionCreate %d\n", (int)st); return 1; }
    VTSessionSetProperty(cs, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(cs, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
    VTSessionSetProperty(cs, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(cs, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@120);
    VTSessionSetProperty(cs, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(20 * 1000 * 1000));
    VTSessionSetProperty(cs, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC);
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(cs);
    for (int f = 0; f < frames; f++) {
        CVPixelBufferRef pb = NULL;
        if (pool) CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb);
        else CVPixelBufferCreate(NULL, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &pb);
        if (CVPixelBufferGetPixelFormatType(pb) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
            CVPixelBufferGetPixelFormatType(pb) != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            CVPixelBufferRelease(pb); CVPixelBufferCreate(NULL, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &pb); }
        fill_frame(pb, f, W, H);
        st = VTCompressionSessionEncodeFrameWithOutputHandler(cs, pb, CMTimeMake(f, 60), CMTimeMake(1, 60), NULL, NULL,
            ^(OSStatus s2, VTEncodeInfoFlags fl, CMSampleBufferRef sb) {
                if (s2 || !sb) { fprintf(stderr, "encode error %d\n", (int)s2); return; }
                CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
                if (!headerDone) {
                    size_t n = 0; int nal = 4;
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, NULL, NULL, &n, &nal);
                    [file appendBytes:"AVCC1\0\0\0" length:8]; uint32_t v = (uint32_t)nal; [file appendBytes:&v length:4];
                    v = (uint32_t)n; [file appendBytes:&v length:4];
                    for (size_t i = 0; i < n; i++) { const uint8_t *p; size_t l; CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, i, &p, &l, NULL, NULL);
                        uint32_t ll = (uint32_t)l; [file appendBytes:&ll length:4]; [file appendBytes:p length:l]; }
                    headerDone = YES;
                }
                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                size_t len = CMBlockBufferGetDataLength(bb); uint32_t l32 = (uint32_t)len;
                NSMutableData *chunk = [NSMutableData dataWithLength:len];
                CMBlockBufferCopyDataBytes(bb, 0, len, chunk.mutableBytes);
                [body appendBytes:&l32 length:4]; [body appendData:chunk];
            });
        CVPixelBufferRelease(pb);
        if (st) { fprintf(stderr, "EncodeFrame %d\n", (int)st); return 1; }
    }
    VTCompressionSessionCompleteFrames(cs, kCMTimeInvalid);
    VTCompressionSessionInvalidate(cs); CFRelease(cs);
    [file appendData:body];
    [file writeToFile:out atomically:YES];
    printf("wrote %s: %dx%d, %d frames, %lu bytes\n", out.UTF8String, W, H, frames, (unsigned long)file.length);
    return 0;
}

// ---------------------------------------------------------------- decode
typedef struct {
    int frames, errors;
    double submit, sumDecode, maxDecode;
    NSMutableArray<NSString *> *hashes;
    NSIndexSet *dump; NSString *dumpdir, *tag; BOOL png, perf;
    int w, h;
} Ctx;

static void write_png(CVPixelBufferRef pb, NSString *path)
{
    CIImage *im = [CIImage imageWithCVPixelBuffer:pb];
    CIContext *cx = [CIContext contextWithOptions:@{ kCIContextUseSoftwareRenderer: @YES }];
    CGImageRef cg = [cx createCGImage:im fromRect:im.extent];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, cg, NULL); CGImageDestinationFinalize(dst);
    CFRelease(dst); CGImageRelease(cg);
}

static void on_frame(void *refcon, void *frameRefcon, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef img, CMTime pts, CMTime dur)
{
    Ctx *c = refcon;
    double ms = now_ms() - c->submit;
    if (status || !img) { c->errors++; fprintf(stderr, "frame %d: decode error %d\n", c->frames, (int)status); c->frames++; return; }
    c->sumDecode += ms; if (ms > c->maxDecode) c->maxDecode = ms;
    int idx = c->frames++;
    if (c->perf) return;
    CVPixelBufferRef pb = (CVPixelBufferRef)img;
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
    c->w = w; c->h = h;
    CC_SHA256_CTX sha; CC_SHA256_Init(&sha);
    NSMutableData *raw = [c->dump containsIndex:idx] ? [NSMutableData dataWithCapacity:(size_t)w * h * 3 / 2] : nil;
    for (int p = 0; p < 2; p++) {
        const uint8_t *b = CVPixelBufferGetBaseAddressOfPlane(pb, p); size_t s = CVPixelBufferGetBytesPerRowOfPlane(pb, p);
        int rows = p ? (h + 1) / 2 : h, bytes = p ? ((w + 1) / 2) * 2 : w;
        for (int y = 0; y < rows; y++) { CC_SHA256_Update(&sha, b + y * s, bytes); if (raw) [raw appendBytes:b + y * s length:bytes]; }
    }
    unsigned char md[32]; CC_SHA256_Final(md, &sha);
    NSMutableString *hx = [NSMutableString string]; for (int i = 0; i < 32; i++) [hx appendFormat:@"%02x", md[i]];
    [c->hashes addObject:[NSString stringWithFormat:@"%d %dx%d %@ %@", idx, w, h,
                          [NSString stringWithFormat:@"%c%c%c%c", (char)(CVPixelBufferGetPixelFormatType(pb) >> 24), (char)(CVPixelBufferGetPixelFormatType(pb) >> 16),
                           (char)(CVPixelBufferGetPixelFormatType(pb) >> 8), (char)CVPixelBufferGetPixelFormatType(pb)], hx]];
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    if (raw) {
        NSString *base = [c->dumpdir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%04d-%dx%d", c->tag, idx, w, h]];
        [raw writeToFile:[base stringByAppendingPathExtension:@"nv12"] atomically:NO];
        if (c->png) write_png(pb, [base stringByAppendingPathExtension:@"png"]);
    }
}

static int decode(NSString *inPath, NSString *decoderLib, int mode /*0 lib, 1 software, 2 any*/, NSString *hashOut,
                  NSIndexSet *dump, NSString *dumpdir, BOOL perf, double fps, BOOL png)
{
    Stream s; if (!read_stream(inPath, &s)) return 1;
    if (decoderLib) {
        void *h = dlopen(decoderLib.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
        void *fac = dlsym(h, "NVDecH264_CreateInstance");
        typedef int32_t (*RegFn)(uint32_t, CFDictionaryRef, void *);
        RegFn reg = (RegFn)dlsym(RTLD_DEFAULT, "VTRegisterVideoDecoderWithInfo");
        if (!fac || !reg) { fprintf(stderr, "no factory or no VTRegisterVideoDecoderWithInfo\n"); return 1; }
        NSDictionary *info = @{ @"CMClassImplementationID": @"local.nvdec264.harness", @"VTRating": @5000, @"VTIsHardwareAccelerated": @YES };
        int32_t st = reg('avc1', (__bridge CFDictionaryRef)info, fac);
        fprintf(stderr, "registered %s -> %d\n", decoderLib.UTF8String, (int)st);
    }
    size_t n = s.ps.count; const uint8_t *ptrs[16]; size_t sizes[16];
    for (size_t i = 0; i < n && i < 16; i++) { ptrs[i] = s.ps[i].bytes; sizes[i] = s.ps[i].length; }
    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, n, ptrs, sizes, (int)s.nalLen, &fmt);
    if (st) { fprintf(stderr, "format description %d\n", (int)st); return 1; }
    NSDictionary *attrs = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                             (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES };
    NSMutableDictionary *spec = [NSMutableDictionary dictionary];
    if (mode == 1) spec[(id)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = @NO;
    if (mode == 0) { spec[(id)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = @YES;
                     spec[(id)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = @YES; }
    Ctx c = { 0 }; c.hashes = [NSMutableArray array]; c.dump = dump; c.dumpdir = dumpdir; c.perf = perf; c.png = png;
    c.tag = mode == 1 ? @"sw" : mode == 2 ? @"any" : decoderLib.lastPathComponent.stringByDeletingPathExtension;
    VTDecompressionOutputCallbackRecord cb = { on_frame, &c };
    VTDecompressionSessionRef ds = NULL;
    st = VTDecompressionSessionCreate(NULL, fmt, (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)attrs, &cb, &ds);
    if (st) { fprintf(stderr, "VTDecompressionSessionCreate %d\n", (int)st); return 1; }
    VTSessionSetProperty(ds, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    CFBooleanRef hw = NULL;
    VTSessionCopyProperty(ds, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, NULL, &hw);
    fprintf(stderr, "session: hardware decoder %s\n", hw == kCFBooleanTrue ? "YES" : "no");
    double t0 = now_ms(), c0 = cpu_ms();
    for (NSUInteger i = 0; i < s.samples.count; i++) {
        if (fps > 0) { double due = t0 + i * 1000.0 / fps, w = due - now_ms(); if (w > 0) usleep((useconds_t)(w * 1000)); }
        NSData *d = s.samples[i];
        CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL;
        CMBlockBufferCreateWithMemoryBlock(NULL, (void *)d.bytes, d.length, kCFAllocatorNull, NULL, 0, d.length, 0, &bb);
        CMSampleTimingInfo ti = { CMTimeMake(1, 60), CMTimeMake((int64_t)i, 60), kCMTimeInvalid };
        size_t sz = d.length;
        CMSampleBufferCreateReady(NULL, bb, fmt, 1, 1, &ti, 1, &sz, &sb);
        c.submit = now_ms();
        VTDecodeInfoFlags info = 0;
        st = VTDecompressionSessionDecodeFrame(ds, sb, 0, NULL, &info);
        if (st) { fprintf(stderr, "DecodeFrame %lu: %d\n", (unsigned long)i, (int)st); c.errors++; }
        CFRelease(sb); CFRelease(bb);
    }
    VTDecompressionSessionWaitForAsynchronousFrames(ds);
    double wall = now_ms() - t0, cpu = cpu_ms() - c0;
    VTDecompressionSessionInvalidate(ds); CFRelease(ds); CFRelease(fmt);
    printf("%s: %d frames %dx%d, %d errors; decode %.2f ms a frame (max %.2f); process CPU %.2f ms a frame = %.1f%% of a core at 60 fps"
           "; wall %.0f ms (%.1f%% of a core over the run)\n",
           c.tag.UTF8String, c.frames, c.w, c.h, c.errors, c.frames ? c.sumDecode / c.frames : 0, c.maxDecode,
           c.frames ? cpu / c.frames : 0, c.frames ? cpu / c.frames * 6.0 : 0, wall, wall > 0 ? cpu / wall * 100 : 0);
    if (hashOut) [[[c.hashes componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"] writeToFile:hashOut atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return c.errors ? 2 : 0;
}

static int psnr(NSString *a, NSString *b, NSString *size)
{
    NSData *x = [NSData dataWithContentsOfFile:a], *y = [NSData dataWithContentsOfFile:b];
    int w = 0, h = 0; sscanf(size.UTF8String, "%dx%d", &w, &h);
    if (!x || !y || x.length != y.length) { fprintf(stderr, "sizes differ\n"); return 1; }
    const uint8_t *p = x.bytes, *q = y.bytes; size_t ny = (size_t)w * h, n = x.length;
    double se[2] = { 0, 0 }; size_t diff[2] = { 0, 0 };
    for (size_t i = 0; i < n; i++) { int d = p[i] - q[i]; int k = i >= ny; se[k] += d * d; if (d) diff[k]++; }
    double my = se[0] / ny, mc = se[1] / (n - ny);
    printf("luma: %zu of %zu bytes differ, PSNR %s dB; chroma: %zu of %zu differ, PSNR %s dB\n",
           diff[0], ny, my ? [NSString stringWithFormat:@"%.2f", 10 * log10(255.0 * 255 / my)].UTF8String : "inf",
           diff[1], n - ny, mc ? [NSString stringWithFormat:@"%.2f", 10 * log10(255.0 * 255 / mc)].UTF8String : "inf");
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        NSString *in = nil, *lib = nil, *hashes = nil, *dumpdir = @".", *make = nil, *size = @"1920x1080";
        int mode = -1, frames = 300; BOOL perf = NO, png = NO; double fps = 0;
        NSMutableIndexSet *dump = [NSMutableIndexSet indexSet];
        for (int i = 1; i < argc; i++) {
            NSString *a = @(argv[i]), *v = i + 1 < argc ? @(argv[i + 1]) : nil;
            if ([a isEqual:@"--in"]) { in = v; i++; }
            else if ([a isEqual:@"--decoder"]) { lib = v; mode = 0; i++; }
            else if ([a isEqual:@"--software"]) mode = 1;
            else if ([a isEqual:@"--any"]) mode = 2;
            else if ([a isEqual:@"--hashes"]) { hashes = v; i++; }
            else if ([a isEqual:@"--dumpdir"]) { dumpdir = v; i++; }
            else if ([a isEqual:@"--dump"]) { for (NSString *t in [v componentsSeparatedByString:@","]) [dump addIndex:(NSUInteger)t.integerValue]; i++; }
            else if ([a isEqual:@"--perf"]) perf = YES;
            else if ([a isEqual:@"--png"]) png = YES;
            else if ([a isEqual:@"--fps"]) { fps = v.doubleValue; i++; }
            else if ([a isEqual:@"--make"]) { make = v; i++; }
            else if ([a isEqual:@"--size"]) { size = v; i++; }
            else if ([a isEqual:@"--frames"]) { frames = v.intValue; i++; }
            else if ([a isEqual:@"--psnr"] && i + 3 < argc) return psnr(@(argv[i + 1]), @(argv[i + 2]), @(argv[i + 3]));
            else { fprintf(stderr, "unknown argument %s\n", argv[i]); return 2; }
        }
        if (make) { int w = 0, h = 0; sscanf(size.UTF8String, "%dx%d", &w, &h); return make_stream(make, w, h, frames); }
        if (!in || mode < 0) { fprintf(stderr, "usage: see the head of vtharness.m\n"); return 2; }
        return decode(in, lib, mode, hashes, dump, dumpdir, perf, fps, png);
    }
}
