// imgdiff: compare two simulator screenshots of the same size.
// usage: imgdiff a.png b.png [threshold=24] [ignore y0-y1 ...] [-mask out.png]
// Prints the number of pixels whose largest channel difference exceeds threshold,
// their bounding box, and a coarse 8x16 grid of changed cells, so stale strips
// along an edge show up as a column or row of marks. Exit 0 always unless I/O fails.
// Build: clang -fobjc-arc -O2 -framework Foundation -framework CoreGraphics -framework ImageIO imgdiff.m -o imgdiff
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

static uint8_t *load(const char *path, size_t *w, size_t *h) {
    NSURL *url = [NSURL fileURLWithPath:@(path)];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img) return NULL;
    *w = CGImageGetWidth(img); *h = CGImageGetHeight(img);
    uint8_t *px = calloc(*w * *h, 4);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(px, *w, *h, 8, *w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(ctx, CGRectMake(0, 0, *w, *h), img);
    CGContextRelease(ctx); CGColorSpaceRelease(cs); CGImageRelease(img);
    return px;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: %s a.png b.png [threshold] [ignore y0-y1 ...] [-mask out.png]\n", argv[0]); return 2; }
        int thr = 24; const char *maskOut = NULL;
        int ign[16][2]; int nign = 0;
        for (int a = 3; a < argc; a++) {
            if (!strcmp(argv[a], "-mask") && a + 1 < argc) { maskOut = argv[++a]; continue; }
            int y0, y1;
            if (sscanf(argv[a], "%d-%d", &y0, &y1) == 2 && nign < 16) { ign[nign][0] = y0; ign[nign][1] = y1; nign++; continue; }
            thr = atoi(argv[a]);
        }
        size_t wa, ha, wb, hb;
        uint8_t *A = load(argv[1], &wa, &ha), *B = load(argv[2], &wb, &hb);
        if (!A || !B) { fprintf(stderr, "cannot read %s\n", A ? argv[2] : argv[1]); return 1; }
        if (wa != wb || ha != hb) { printf("size differs %zux%zu vs %zux%zu\n", wa, ha, wb, hb); return 0; }
        enum { GX = 8, GY = 16 };
        size_t grid[GY][GX] = {{0}};
        size_t n = 0, x0 = wa, y0 = ha, x1 = 0, y1 = 0;
        uint8_t *mask = maskOut ? calloc(wa * ha, 4) : NULL;
        for (size_t y = 0; y < ha; y++) {
            // CGBitmapContext rows are top-down in memory here (image drawn into a flipped-less context
            // keeps row 0 at the top for PNG sources), so y counts from the top as in the screenshot.
            int skip = 0;
            for (int k = 0; k < nign; k++) if ((int)y >= ign[k][0] && (int)y <= ign[k][1]) skip = 1;
            for (size_t x = 0; x < wa; x++) {
                const uint8_t *p = A + (y * wa + x) * 4, *q = B + (y * wa + x) * 4;
                int d = 0;
                for (int c = 0; c < 3; c++) { int e = abs((int)p[c] - (int)q[c]); if (e > d) d = e; }
                if (mask) { uint8_t *m = mask + (y * wa + x) * 4; m[3] = 255; if (d > thr && !skip) m[0] = 255; else m[0] = m[1] = m[2] = p[1] / 4; }
                if (skip || d <= thr) continue;
                n++;
                if (x < x0) x0 = x; if (y < y0) y0 = y; if (x > x1) x1 = x; if (y > y1) y1 = y;
                grid[y * GY / ha][x * GX / wa]++;
            }
        }
        double pct = 100.0 * n / (double)(wa * ha);
        if (n) printf("%zu px differ (%.3f%%), bbox x %zu-%zu y %zu-%zu\n", n, pct, x0, x1, y0, y1);
        else printf("0 px differ\n");
        size_t cell = (wa / GX) * (ha / GY);
        for (int gy = 0; gy < GY && n; gy++) {
            char row[GX + 1];
            for (int gx = 0; gx < GX; gx++) {
                double f = (double)grid[gy][gx] / cell;
                row[gx] = f == 0 ? '.' : f < 0.01 ? ':' : f < 0.10 ? 'o' : '#';
            }
            row[GX] = 0;
            printf("  %s\n", row);
        }
        if (mask) {
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef ctx = CGBitmapContextCreate(mask, wa, ha, 8, wa * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            CGImageRef img = CGBitmapContextCreateImage(ctx);
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(maskOut)], CFSTR("public.png"), 1, NULL);
            CGImageDestinationAddImage(dst, img, NULL);
            CGImageDestinationFinalize(dst);
            CFRelease(dst); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
        }
        free(A); free(B); free(mask);
    }
    return 0;
}
