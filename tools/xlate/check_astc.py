#!/usr/bin/env python3
"""Compare the iOS simulator ASTC kernel on both host GPUs. Requires Xcode and an installed simulator runtime."""
import argparse
import os
from pathlib import Path
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / 'build/xlate'
SIZES = '4x4 5x4 5x5 6x5 6x6 8x5 8x6 8x8 10x5 10x6 10x8 10x10 12x10 12x12'.split()


def make_blocks(directory, size):
    """Ask Xcode's ARM encoder for real blocks, including blocks with multiple partitions."""
    bw, bh = map(int, size.split('x'))
    w, h = 64 * bw, 32 * bh
    src = directory / 'data.tga'
    tex = directory / 'data.ktx'
    raw = directory / 'data.raw'
    with src.open('wb') as f:
        f.write(struct.pack('<BBBHHBHHHHBB', 0, 0, 2, 0, 0, 0, 0, 0, w, h, 32, 40))
        for y in range(h):
            for x in range(w):
                f.write(bytes(((x ^ y) % 256, (x * 7 + y * 31) % 256, (x + y) % 256,
                               255 if x < w // 2 else (x * y) % 256)))
    subprocess.run(['xcrun', 'TextureConverter', '--compressor=ARM', '--compression_format=ASTC' + size,
                    '--alpha_mode=Preserve', '--compression_quality=Normal', '--max_mipmaps=1',
                    '--output=' + str(tex), str(src)], check=True)
    data = tex.read_bytes()
    if not data.startswith(b'\xabKTX 11\xbb\r\n\x1a\n\x01\x02\x03\x04'):
        raise ValueError('Expected little-endian KTX 1')
    offset = 64 + struct.unpack_from('<I', data, 60)[0]
    length = struct.unpack_from('<I', data, offset)[0]
    blocks = data[offset + 4:offset + 4 + length]
    if length != 64 * 32 * 16 or len(blocks) != length:
        raise ValueError('Unexpected compressed texture size')
    raw.write_bytes(blocks)
    return raw


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('metallib', type=Path)
    parser.add_argument('--translator', type=Path, help='Directory with a candidate dylib for this test process only')
    parser.add_argument('--full', action='store_true', help='Test all 14 ASTC block sizes')
    args = parser.parse_args()
    if not args.metallib.is_file():
        parser.error('Supply MTLSimDriver.framework/default.metallib')
    env = dict(os.environ)
    for key in ('ASTC_BLOCKS', 'ASTC_GRID', 'NVMTL_XLATE_SUBST', 'DYLD_LIBRARY_PATH'):
        env.pop(key, None)
    if args.translator:
        if not (args.translator / 'libnvmtl_translate.dylib').is_file():
            parser.error('Missing candidate translator')
        env.update(DYLD_LIBRARY_PATH=str(args.translator.resolve()), NVMTL_PROCESS_ENV='1',
                   NVMTL_SPVCACHE_OFF='1', NVMTL_REFLCACHE_OFF='1', NVMTL_LOG_PATH=str(BUILD / 'check-astc.log'))
    count = 0
    with tempfile.TemporaryDirectory() as tmp:
        for size in SIZES if args.full else ['4x4', '6x6', '12x12']:
            raw = make_blocks(Path(tmp), size)
            cases = [('encoded', 0, 0), ('encoded', 0, 1), ('encoded', 1, 0), ('mix', 0, 0)]
            if size == '4x4':
                cases += [('plausible', 0, 0), ('zero', 0, 0), ('void', 0, 0)]
            for fill, mode, srgb in cases:
                case = dict(env, ASTC_FILL=fill)
                if fill == 'encoded':
                    case['ASTC_BLOCKS'] = str(raw)
                print(f'{size} {fill} mode={mode} sRGB={srgb}', flush=True)
                r = subprocess.run([BUILD / 'astctest', args.metallib, size, str(mode), str(srgb)],
                                   env=case, text=True, capture_output=True, timeout=240)
                if r.returncode or 'SAME:' not in r.stdout:
                    raise SystemExit(r.stdout + r.stderr)
                print(r.stdout.splitlines()[-1], flush=True)
                count += 1
    print(f'Passed {count} comparisons of 2048 blocks each')


if __name__ == '__main__':
    main()
