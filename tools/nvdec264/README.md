# nvdec264: a lighter H.264 hardware decoder for the T2000 (2026-12-18)

nullmoth 3.2 decodes H.264 on the Quadro T2000 with its own closed library
`/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvdec_h264_t2d.dylib` (NVDEC; VideoToolbox rating 1000).
Streaming a desktop in Relaydesk (the author's own remote-desktop app, not published) at 1080p60 it took 70% of a core and 10.5 ms a frame, more than
Apple's software decoder. This folder builds a patched copy of that library that does the same work with far less CPU,
and the tools to check and install it.

## Why the H.264 path was heavy

From `sample` of Relaydesk and the disassembly (`otool -tV`), three CPU costs, none of them in NVDEC:

| Cost | Where | Share of a core |
|---|---|---|
| Untiling one byte at a time, address recomputed per byte | `nvd264_detile` | ~41% |
| Busy-wait on the NVDEC completion semaphore: `clock_gettime` in a tight loop for the whole engine time (~4-5 ms a frame) | `decode_pending` 0x7794 | ~23% |
| Untile into a malloc'd staging copy, then `memcpy` row by row into the pixel buffer | `emit_picture` | ~3.5% |

The premise that HEVC untiles on the GPU does not hold: `libnvdec_hevc.dylib` also untiles on the CPU
(`nvd265_detile` / `detile_row`), only 8 bytes at a time and split over threads with `dispatch_apply`. Its wait
spins for 0.1 ms and then `nanosleep`s 50 us between polls. Those two things are why H.265 cost 31%.

NVDEC writes the classic (pre-Blackwell) block-linear layout: 64-byte × 16-row tiles of 1 KB, and inside a tile
16-byte × 4-row runs ordered x16, y4, x32, y8 (`vendor/nvenc/src/blocklinear.c`, `nvenc_in_offset`; the same formula
the library computes per byte in mode 0). 16 bytes of a row are always contiguous, so untiling is a memory-bound copy
of 16-byte runs. Done that way it costs ~0.6 ms a 1080p frame on one core.

### Why not untile on the GPU (copy engine / 2D engine)

It is possible in principle: the copy engine converts this block-linear layout to pitch-linear. But the decoder is a
closed binary with no source in the nullmoth tree (docs/PROVENANCE.md: "Their sources are not in this repository"). A
GPU untile would mean adding a copy-engine channel, semaphores and an IOSurface import (to write into VideoToolbox's
pixel buffer) inside it. What it could save is the remaining CPU untile, ~4% of a core at 1080p60 after this patch.
The other route, nullmoth's open `libnvencvt` decoder (`NVMTL_NVENCVT=Relaydesk`, measured below), untiles on the CPU
too and busy-waits the same way.

## The patch (make_t2d_fast.py)

The input is the installed library, SHA-256 `fdfd6e9c…` (the script refuses anything else and checks the bytes at
every site). What the library asks NVDEC to do is unchanged; all three changes are CPU-side:

1. `nvd264_detile` (0x80c0, 720 bytes, exported) is replaced by `fastpath.c`: the same untiling in 16-byte runs
   (`nvd264_detile_fast` at the same address, then the shared loop `untile_core` and `emit_untile`; 650 bytes, no
   relocations except its own calls).
2. The busy-wait (0x7794..0x77f2) is replaced in place by `waitloop.s`: poll, then sleep 50 µs, as the HEVC library
   does after 0.1 ms; ends on the semaphore, the channel error notifier, or after 2^33 TSC ticks (3.2 s here; the
   original gave up after 2 s). The sleep is the `select` system call (no file descriptors, 50 µs timeout) made
   directly, because the library imports no sleep function. Measured: it notices a release 37 µs later on average
   (68 µs at worst), and uses 3% of a core while waiting.
3. `emit_picture` (`emitpatch.s`) skips the staging copy (0x15c1 → 0x1647). Where it copied the staging rows into
   the pixel buffer (0x1718), it calls `emit_untile`, which untiles the visible (cropped) picture straight into it.
   Same rows, same bytes.

Output: `build/nvdec264/libnvdec_h264_t2d_fast.dylib`, signed ad hoc, SHA-256 `47c5c05e…` (`build.sh` reproduces
it byte for byte).

## Checked (test.sh, all in a test process; nothing installed)

- Bit-identical decoded pictures (SHA-256 of every frame) between the original library, the patched one and Apple's
  software decoder:
  - synthetic 1080p stream, 300 frames (Apple's software encoder, High profile, CABAC);
  - 1000×562 stream, 120 frames (partial tiles, a width that is not a multiple of 16);
  - 900 frames of the real Relaydesk H.264 stream, recorded with `libvtinject.dylib`. A desktop with a video
    stress-test clip playing; snapshots of frames 0/450/899 are identical, PSNR = ∞.
- Three crop variants made with `spscrop.py` (left/top crop of 16 px / 8 rows, 2 px / 2 rows, and an odd small
  size): patched = original, bit for bit. Both NVDEC libraries place the crop window where the H.264 spec does.
  Apple's software decoder leaves the picture at the coded origin with a left/top crop. That difference is old, and
  real streams almost never crop left/top.
- `waittest`: the new wait copied out of the built library and run alone. It covers an already-signalled semaphore, a
  counter that wrapped past the target, a release 5 ms later, the error notifier, and the timeout.
- The `select` sleep works under VTDecoderXPCService's sandbox profile (`sandbox-exec` with that profile, only exec of
  the test binary added). That matters because Safari and QuickTime decode there with this library.

## Numbers (2026-12-18, everyday boot, BOOST=0, 1080p60 server desktop with a video playing)

Relaydesk with `--watch-only` (`top` for CPU, `powermetrics` for power). The patched library was put into
Relaydesk with `DYLD_INSERT_LIBRARIES=build/nvdec264/libvtinject.dylib NVDEC264_DYLIB=…` (rating 1500, this process
only):

| Decoder | Relaydesk + decoder service CPU | Decode a frame | Package power |
|---|---|---|---|
| H.264 hardware, stock library (2 runs) | 69.8% | 10.2-10.7 ms | 12.1-16.3 W |
| H.264 hardware, **patched** (4 runs: 2 of the final build, 2 with an earlier, count-based wait timeout) | **17.1-18.3%** | **4.8-4.9 ms** | 8.4-9.4 W (one 16.0 W run: Firefox on the Mac at ~20% meanwhile) |
| H.265 hardware, stock (2 runs) | 30.6-35.3% | 3.1-3.3 ms | 8.5-13.4 W |
| H.264 software (Apple) | 40.1% (14.1 + 26.0 in VTDecoderXPCService) | 4.2-4.5 ms | 9.0 W |
| H.264 hardware, nullmoth's open libnvencvt (`NVMTL_NVENCVT=Relaydesk`) | 45.8% | 4.6 ms | 11.6 W |

Power varies with whatever else runs, so CPU is the number to go by.

Decoder alone (`vtharness --perf --fps 60` on the 900-frame recording; CPU of the decoding process per frame):

| Build | CPU a frame | at 60 fps | Decode a frame |
|---|---|---|---|
| stock | 10.5 ms | 63% of a core | 10.5 ms |
| 16-byte untile only | 5.0 ms | 30% | 5.0 ms |
| + sleeping wait (v1) | 1.6 ms | 9.6% | 5.1 ms |
| + no staging copy (final) | 1.25-1.3 ms | 7.5-7.7% | 4.9-5.0 ms |

What is left of the 5 ms decode time is NVDEC itself at the GPU's current clocks; it is under Relaydesk's 6 ms
"switch to software" check.

## Files

- `fastpath.c`, `waitloop.s`, `emitpatch.s`: the new code. `make_t2d_fast.py`: places it (SHA-checked input, checked
  bytes at every site, branch relocations resolved, everything else refused). `--no-wait` / `--no-direct` leave out
  change 2 / 3 for A/B tests.
- `build.sh`: copies the installed library to `build/nvdec264/libnvdec_h264_t2d.orig.dylib` (read only), builds the
  patched one and the test tools.
- `test.sh [dylib]`: all the checks above plus CPU per frame, original vs patched. Prints PASS/FAIL.
- `vtharness.m`: VideoToolbox decode with a chosen library, software or any decoder. Per-frame hashes, NV12/PNG dumps,
  timing, `--make` for synthetic streams, `--psnr`.
- `vtinject.c`: `DYLD_INSERT_LIBRARIES` library for Relaydesk test runs (`NVDEC264_DYLIB` registers a decoder in that
  process, `NVDEC264_RECORD` records the stream it decodes).
- `spscrop.py`: rewrites the SPS crop of a recorded stream. `waittest.c`: the wait loop on its own.
- `install.sh [--status | --undo]`: see below.

## Installing

`tools/nvdec264/install.sh` backs up the stock library (and the bundle seal and plugin as they were) to
`/Library/NullMoth/backup-nvdec264-fdfd6e9c`. It installs the tested build (SHA pinned) and re-seals the bundle: the
plugin's code and UUID stay the same, and `codesign --verify --strict` passes. `--undo` puts the stock library back
the same way; `--status` says which one is installed. Tried end to end on a copy of the bundle: install, again,
undo; the copy came back byte-identical to the live bundle.

- One copy for both boots. Apps load it at their next start: Relaydesk, and VTDecoderXPCService for
  Safari/QuickTime. WindowServer never loads it, and no restart is needed.
- A nullmoth reinstall or update puts the stock library back.

## Not done here

- `libnvdec_hevc.dylib` could get the same treatment: a 16-byte untile without the staging copy. Its wait already
  sleeps. H.265 hardware would then likely drop from ~31-35% to a similar ~18%.
