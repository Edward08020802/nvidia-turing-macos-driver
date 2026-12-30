// fastpath.c: replacement code spliced into nullmoth's libnvdec_h264_t2d.dylib by make_t2d_fast.py (2026-12-18).
//
// The carried H.264 decoder (no source in the nullmoth tree) wasted the CPU in three places, measured with `sample` in
// Relaydesk at 1080p60 (69.8% of a core, 10.3 ms a frame):
//   1. nvd264_detile untiled each decoded frame ONE BYTE at a time with the address recomputed per byte (~41% of a core).
//      NVDEC writes the classic (pre-Blackwell) block-linear layout: 64-byte x 16-row tiles of 1 KB, inside a tile
//      16-byte x 4-row runs ordered x16, y4, x32, y8 (vendor/nvenc/src/blocklinear.c, nvenc_in_offset). 16 bytes in a
//      row are always contiguous, so rows are copied with 16-byte loads and stores here.
//   2. decode_pending busy-waited on the NVDEC completion semaphore, calling clock_gettime in a tight loop for the whole
//      engine time (~23% of a core). waitloop.s replaces that loop in place: it sleeps 50 us between polls, as
//      libnvdec_hevc.dylib does after its first 0.1 ms.
//   3. emit_picture untiled into a malloc'd staging copy and then memcpy'd the visible rows into VideoToolbox's pixel
//      buffer (~3.5% of a core). emit_untile writes the visible (cropped) rows straight into the pixel buffer instead.
//
// Rules for this file: it is copied as raw bytes into the library's __text, so it must be position-independent code
// with no globals, no string or float constants and no calls except to its own functions (make_t2d_fast.py resolves
// those branches and refuses any other relocation).
// nvd264_detile_fast must be the first function (it replaces nvd264_detile at the same address, which stays exported);
// all of it must fit in the old function's 720 bytes.
#include <stdint.h>
#include <stddef.h>
#include <emmintrin.h>

// Offsets inside the decoder state, read from the original nvd264_detile / nvd264_geometry (otool -tV):
#define DEC_SPS_INDEX      0xc9e4   // int: active SPS slot, < 0 = none
#define SPS_STRIDE         0x460    // slot i at dec + i * 0x460
#define SPS_WIDTH_MBS      0x620    // int: PicWidthInMbs
#define SPS_HEIGHT_MAPS    0x624    // int: PicHeightInMapUnits
#define SPS_FRAME_MBS_ONLY 0x628    // int: frame_mbs_only_flag
#define SPS_CROP_LEFT      0x634    // int: frame_crop_left_offset (x 2 = pixels for 4:2:0)
#define SPS_CROP_TOP       0x63c    // int: frame_crop_top_offset (x 2 * (2 - frame_mbs_only_flag) = rows)
#define DEC_SURF_LUMA      0xc9f0   // uint8_t *: surface i's CPU mapping at + i * 0x38
#define DEC_SURF_CHROMA    0xca00   // int64: chroma plane offset from the luma mapping, + i * 0x38
#define DEC_SURF_STRIDE    0x38
#define DEC_PITCH_LUMA     0xce4c   // uint32: plane pitch in bytes (multiple of 64)
#define DEC_PITCH_CHROMA   0xce54

#define RD32(p, off) (*(const int32_t *)((const uint8_t *)(p) + (off)))

static void untile_core(const uint8_t *dec, int surf, uint8_t *dy, size_t ystride, uint8_t *duv, size_t uvstride,
                        uint32_t x0, uint32_t y0, uint32_t w, uint32_t h);   // below: nvd264_detile_fast must come first

// Same arguments as the original nvd264_detile: (dec, surface, mode, luma dst, luma stride, chroma dst, chroma stride on
// the stack): the whole coded picture (PicWidthInMbs * 16 bytes x frame height rows), no crop, as the original. Mode 0
// is the classic layout; the Blackwell layouts (modes 1, 2) belong to libnvdec_h264.dylib, which this patch does not
// touch, and are refused here (nothing written). Since the patch emit_picture no longer calls it; it stays because the
// symbol is exported.
void nvd264_detile_fast(const uint8_t *dec, int surf, int mode, uint8_t *dy, size_t ystride, uint8_t *duv, size_t uvstride)
{
    int32_t idx = RD32(dec, DEC_SPS_INDEX);
    if (idx < 0 || mode != 0) return;
    const uint8_t *sps = dec + (size_t)idx * SPS_STRIDE;
    int32_t width = RD32(sps, SPS_WIDTH_MBS) << 4;
    int32_t height = ((2 - RD32(sps, SPS_FRAME_MBS_ONLY)) * RD32(sps, SPS_HEIGHT_MAPS)) << 4;
    if (height <= 0 || width <= 0) return;
    untile_core(dec, surf, dy, ystride, duv, uvstride, 0, 0, (uint32_t)width, (uint32_t)height);
}

// Called by the patched emit_picture once it holds the locked pixel buffer, in place of its two memcpy loops over the
// staging copy: the visible picture (w x h, already clamped to the pixel buffer by emit_picture; packed = h << 32 | w)
// from crop offset (left, top) of the active SPS, exactly the rows and bytes those loops copied.
void emit_untile(const uint8_t *dec, int surf, uint8_t *dy, size_t ystride, uint8_t *duv, size_t uvstride, uint64_t packed)
{
    int32_t w = (int32_t)packed, h = (int32_t)(packed >> 32);
    int32_t idx = RD32(dec, DEC_SPS_INDEX);
    if (idx < 0 || w <= 0 || h <= 0) return;
    const uint8_t *sps = dec + (size_t)idx * SPS_STRIDE;
    int32_t left = RD32(sps, SPS_CROP_LEFT) * 2;
    int32_t top = RD32(sps, SPS_CROP_TOP) * (4 - 2 * RD32(sps, SPS_FRAME_MBS_ONLY));
    untile_core(dec, surf, dy, ystride, duv, uvstride, (uint32_t)left, (uint32_t)top, (uint32_t)w, (uint32_t)h);
}

// Both planes of surface `surf`: luma rows y0 .. y0+h-1, bytes x0 .. x0+w-1, into dy (ystride); then, when h >= 2,
// interleaved chroma rows y0/2 .. y0/2+h/2-1, bytes (x0 & ~1) .. +w-1, into duv (uvstride). Byte (x, y) of a plane
// lies at ((y/16)*wgob + x/64)*1024 + (y&3)*16 + (y&4)*32 + (y&8)*64 + (x&15) + (x&16)*4 + (x&32)*8 (wgob = pitch / 64),
// exactly what the original computes per byte. Aligned 16-byte runs are copied whole, anything else byte by byte.
__attribute__((noinline)) static void untile_core(const uint8_t *dec, int surf, uint8_t *dy, size_t ystride, uint8_t *duv,
                                                  size_t uvstride, uint32_t x0, uint32_t y0, uint32_t w, uint32_t h)
{
    const uint8_t *src = *(const uint8_t *const *)(dec + DEC_SURF_LUMA + (size_t)surf * DEC_SURF_STRIDE);
    const int64_t chromaOff = *(const int64_t *)(dec + DEC_SURF_CHROMA + (size_t)surf * DEC_SURF_STRIDE);
    uint8_t *dst = dy;
    size_t dstride = ystride;
    uint32_t rows = h, wgob = (uint32_t)RD32(dec, DEC_PITCH_LUMA) >> 6;
    for (int plane = 0;; plane++) {
        for (uint32_t r = 0; r < rows; r++) {
            uint32_t y = y0 + r;
            const uint8_t *s = src + ((size_t)((y >> 4) * wgob) << 10) + (((y & 3) << 4) | ((y & 4) << 5) | ((y & 8) << 6));
            uint8_t *d = dst + (size_t)r * dstride;
            for (uint32_t x = x0, end = x0 + w; x < end;) {
                const uint8_t *p = s + ((size_t)(x >> 6) << 10) + ((x & 16) << 2) + ((x & 32) << 3) + (x & 15);
                if (!(x & 15) && end - x >= 16) {
                    _mm_storeu_si128((__m128i *)d, _mm_loadu_si128((const __m128i *)p));
                    d += 16; x += 16;
                } else {
                    *d++ = *p; x++;
                }
            }
        }
        if (plane || h < 2) return;
        src += chromaOff; dst = duv; dstride = uvstride;   // interleaved chroma: same bytes a row, half the rows
        rows = h / 2; x0 &= ~1u; y0 /= 2; wgob = (uint32_t)RD32(dec, DEC_PITCH_CHROMA) >> 6;
    }
}
