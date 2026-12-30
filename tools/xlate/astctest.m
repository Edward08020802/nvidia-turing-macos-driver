// astctest.m: runs the iOS simulator's own ASTC decoder (`astc` in MTLSimDriver.framework/default.metallib of the
// simulator runtime; the simulator decodes ASTC textures on the host GPU with it) on every Metal device of this Mac with
// the same blocks and tables, and compares the decoded pixels bit for bit. The T2000 runs it through nullmoth's
// translator (refused before the 2026-12-19 union_view fix); the Intel GPU runs it on Apple's own driver.
// Build: xcrun clang -fobjc-arc -framework Foundation -framework Metal tools/xlate/astctest.m -o build/xlate/astctest
// Run:   build/xlate/astctest <default.metallib> [block WxH, 4x4] [decodeMode 0] [sRGB 0]
// ASTC_BLOCKS may name raw, tightly packed 16-byte blocks for ASTC_GRID (default 64x32).
// The synthetic partition table exercises all legal indices. This checks GPU parity, not ASTC conformance.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

typedef struct {
    uint32_t width, height, sourceBytesPerRow, outputBytesPerRow;
    uint8_t sRGB, pad[3];
    uint32_t offsetToAImage, offsetToBImage, offsetToModImage, twiddleShift, blockOffsetX, blockOffsetY, decodeMode, blockWidth, blockHeight;
} DecodeParameters;

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { printf("usage: astctest <default.metallib> [WxH] [decodeMode] [sRGB]\n"); return 2; }
        _Static_assert(sizeof(DecodeParameters) == 56, "layout");
        uint32_t bw = 4, bh = 4, mode = argc > 3 ? (uint32_t)atoi(argv[3]) : 0, srgb = argc > 4 ? (uint32_t)atoi(argv[4]) : 0;
        if (argc > 2) sscanf(argv[2], "%ux%u", &bw, &bh);
        NSData *lib = [NSData dataWithContentsOfFile:@(argv[1])];
        if (!lib.length) { fprintf(stderr, "cannot read %s\n", argv[1]); return 2; }
        uint32_t BX = 64, BY = 32;
        if (getenv("ASTC_GRID") && sscanf(getenv("ASTC_GRID"), "%ux%u", &BX, &BY) != 2) return 2;
        if (bw < 4 || bw > 12 || bh < 4 || bh > 12 || !BX || !BY || BX > 4096/bw || BY > 4096/bh) return 2;
        const uint32_t W = BX * bw, H = BY * bh;
        const char *fill = getenv("ASTC_FILL") ?: "mix";
        const size_t nblk = (size_t)BX * BY, stride = 1024 * bw * bh, TAB = 3 * stride;
        uint32_t *blocks = malloc(nblk * 16);
        uint8_t *tab = malloc(TAB), *ztab = malloc(TAB);
        uint32_t x = 88172645u;
        #define XS() (x ^= x << 13, x ^= x >> 17, x ^= x << 5, x)
        for (size_t i = 0; i < nblk * 4; i++) blocks[i] = XS();
        // a quarter of the blocks get a plausible single-partition header (block mode bits of a common 4x4 weight grid,
        // colour endpoint mode 8 = LDR RGB direct), so not every block decodes as an error block
        for (size_t b = 0; b < nblk; b += 4) blocks[4 * b] = (blocks[4 * b] & ~0x1FFFu) | 0x0042u | (8u << 13);
        if (!strcmp(fill, "zero")) memset(blocks, 0, nblk * 16);
        // void-extent blocks: a constant colour (block mode 0x1FC, the RGBA16 colour in the top 64 bits)
        if (!strcmp(fill, "void")) for (size_t b = 0; b < nblk; b++) { blocks[4*b] = 0xFFFFFDFCu; blocks[4*b+1] = 0xFFFFFFFFu; blocks[4*b+2] = 0x80004000u; blocks[4*b+3] = 0xFFFF2000u; }
        if (!strcmp(fill, "plausible")) for (size_t b = 0; b < nblk; b++) blocks[4 * b] = (blocks[4 * b] & ~0x1FFFu) | 0x0042u | (8u << 13);
        if (getenv("ASTC_BLOCKS")) {
            NSData *data = [NSData dataWithContentsOfFile:@(getenv("ASTC_BLOCKS"))];
            if (data.length != nblk * 16) { fprintf(stderr, "expected %zu bytes of ASTC blocks\n", nblk * 16); return 2; }
            memcpy(blocks, data.bytes, data.length);
        }
        // The three consecutive tables correspond to 2, 3 and 4 partitions. A random
        // value in 0..3 for every table can read uninitialized color endpoints.
        for (size_t i = 0; i < TAB; i++) { tab[i] = (uint8_t)(XS() % (2 + i / stride)); ztab[i] = 0; }
        NSMutableArray<NSData *> *results = [NSMutableArray array];
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        int rc = 0;
        for (id<MTLDevice> dev in MTLCopyAllDevices()) {
            NSError *e = nil;
            dispatch_data_t dd = dispatch_data_create(lib.bytes, lib.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            id<MTLLibrary> L = [dev newLibraryWithData:dd error:&e];
            id<MTLFunction> fn = [L newFunctionWithName:@"astc"];
            id<MTLComputePipelineState> ps = fn ? [dev newComputePipelineStateWithFunction:fn error:&e] : nil;
            if (!ps) { printf("%s: astc REFUSED: %s\n", dev.name.UTF8String, e.localizedDescription.UTF8String ?: "(no error)"); rc = 1; continue; }
            DecodeParameters p = { W, H, BX * 16, W * 16, (uint8_t)srgb, {0}, 0, 0, 0, 0, 0, 0, mode, bw, bh };
            id<MTLBuffer> in = [dev newBufferWithBytes:blocks length:nblk * 16 options:MTLResourceStorageModeShared];
            id<MTLBuffer> pt = [dev newBufferWithBytes:tab length:TAB options:MTLResourceStorageModeShared];
            id<MTLBuffer> zt = [dev newBufferWithBytes:ztab length:TAB options:MTLResourceStorageModeShared];
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
            td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
            id<MTLTexture> out = [dev newTextureWithDescriptor:td];
            id<MTLCommandQueue> q = [dev newCommandQueue];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps];
            [ce setBuffer:in offset:0 atIndex:0]; [ce setBuffer:pt offset:0 atIndex:1];
            [ce setBytes:&p length:sizeof p atIndex:2]; [ce setBuffer:zt offset:0 atIndex:3];
            [ce setTexture:out atIndex:0];
            [ce dispatchThreads:MTLSizeMake(BX, BY, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) { printf("%s: command buffer status %ld (%s)\n", dev.name.UTF8String, (long)cb.status, cb.error.localizedDescription.UTF8String); rc = 1; continue; }
            NSMutableData *px = [NSMutableData dataWithLength:(size_t)W * H * 16];
            [out getBytes:px.mutableBytes bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            const float *f = px.bytes; size_t black = 0;
            for (size_t i = 0; i < (size_t)W * H; i++) if (!f[4*i] && !f[4*i+1] && !f[4*i+2]) black++;
            printf("%s: decoded %ux%u px (blocks %ux%u), %zu black, px0 = %.4f %.4f %.4f %.4f\n", dev.name.UTF8String, W, H, bw, bh, black, f[0], f[1], f[2], f[3]);
            [results addObject:px]; [names addObject:dev.name];
        }
        if (results.count == 2) {
            const uint32_t *a = results[0].bytes, *b = results[1].bytes; size_t n = results[0].length / 4, bad = 0, first = SIZE_MAX;
            for (size_t i = 0; i < n; i++) if (a[i] != b[i]) { bad++; if (first == SIZE_MAX) first = i; }
            if (bad) {
                size_t pixel = first / 4, block = (pixel / W / bh) * BX + (pixel % W / bw);
                printf("MISMATCH: %zu of %zu channels differ, first at pixel %zu (%08x vs %08x), block %zu (%08x %08x %08x %08x)\n",
                       bad, n, pixel, a[first], b[first], block, blocks[4*block], blocks[4*block+1], blocks[4*block+2], blocks[4*block+3]);
            }
            else printf("SAME: all %zu channels bit-identical on both GPUs\n", n);
            if (bad) rc = 1;
        } else rc = 1;
        return rc;
    }
}
