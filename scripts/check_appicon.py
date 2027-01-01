#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Verify the generated iOS app icon PNG.

Checks (exit code 0 = all good):
  1. PNG magic bytes
  2. IHDR: width == 1024, height == 1024
  3. IHDR: bit depth == 8, colour type == 2 (truecolor RGB) -> NO alpha
  4. no tRNS chunk / no alpha anywhere in the file
  5. image actually decodes (zlib inflate of IDAT) and all rows are 3*1024 wide
  6. corner pixel is the deep blue background (#1A5FB4)
  7. centre of the play triangle is (near) white
  8. triangle colour ratio is sane (not a solid square, not a full white blob)

Usage: python3 scripts/check_appicon.py [file.png]
"""

import os
import struct
import sys
import zlib

SIZE = 1024
BLUE = (0x1A, 0x5F, 0xB4)


def read_chunks(data):
    assert data[:8] == b'\x89PNG\r\n\x1a\n', 'not a PNG (bad magic)'
    pos = 8
    chunks = []
    while pos < len(data):
        (ln,) = struct.unpack('>I', data[pos:pos + 4])
        tag = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + ln]
        (crc,) = struct.unpack('>I', data[pos + 8 + ln:pos + 12 + ln])
        ok = (zlib.crc32(tag + body) & 0xffffffff) == crc
        chunks.append((tag, body, ok))
        pos += 12 + ln
    return chunks


def main():
    default = os.path.join(
        os.path.dirname(os.path.abspath(__file__)), '..',
        'HaiJiaoPlayer', 'Resources', 'Assets.xcassets',
        'AppIcon.appiconset', 'AppIcon-1024.png')
    path = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else default)

    problems = []
    if not os.path.isfile(path):
        print('FAIL: file not found: %s' % path)
        return 1

    data = open(path, 'rb').read()
    print('file    : %s' % path)
    print('bytes   : %d' % len(data))

    chunks = read_chunks(data)
    tags = [c[0] for c in chunks]
    print('chunks  : %s' % ', '.join(t.decode('latin1') for t in tags))

    for tag, body, ok in chunks:
        if not ok:
            problems.append('CRC mismatch in %s' % tag.decode('latin1'))

    ihdr = [c for c in chunks if c[0] == b'IHDR']
    if not ihdr:
        problems.append('no IHDR chunk')
        print('FAIL: no IHDR')
        return 1
    w, h, depth, ctype, comp, filt, inter = struct.unpack('>IIBBBBB', ihdr[0][1])
    print('IHDR    : %dx%d depth=%d color_type=%d (2=truecolor RGB, 6=RGBA) '
          'compression=%d filter=%d interlace=%d'
          % (w, h, depth, ctype, comp, filt, inter))

    if w != SIZE or h != SIZE:
        problems.append('size is %dx%d, expected %dx%d' % (w, h, SIZE, SIZE))
    if depth != 8:
        problems.append('bit depth %d != 8' % depth)
    if ctype != 2:
        problems.append('color type %d != 2 (has alpha / not truecolor RGB)' % ctype)
    if ctype == 3:
        problems.append('palette PNG not allowed for iOS icons')
    if b'tRNS' in tags:
        problems.append('tRNS chunk present -> transparency')

    # decode
    idat = b''.join(c[1] for c in chunks if c[0] == b'IDAT')
    if not idat:
        problems.append('no IDAT')
    raw = zlib.decompress(idat)
    stride = w * 3
    expect = (stride + 1) * h
    if len(raw) != expect:
        problems.append('decoded size %d != expected %d' % (len(raw), expect))

    def px(x, y):
        off = y * (stride + 1) + 1 + x * 3
        return (raw[off], raw[off + 1], raw[off + 2])

    # corner must be background blue
    for (cx, cy) in ((0, 0), (SIZE - 1, 0), (0, SIZE - 1), (SIZE - 1, SIZE - 1)):
        p = px(cx, cy)
        if p != BLUE:
            problems.append('corner (%d,%d) is %s, expected %s' % (cx, cy, p, BLUE))

    # centre of the triangle must be white-ish
    c = px(512, 512)
    print('centre  : %s (expect near-white)' % (c,))
    if c[0] < 200 or c[1] < 200 or c[2] < 200:
        problems.append('triangle centre %s is not white' % (c,))

    # classify pixels
    whiteish = 0
    bluish = 0
    other = 0
    for y in range(0, SIZE, 2):
        for x in range(0, SIZE, 2):
            p = px(x, y)
            if p[0] > 200 and p[1] > 200 and p[2] > 200:
                whiteish += 1
            elif abs(p[0] - BLUE[0]) < 12 and abs(p[1] - BLUE[1]) < 12 and abs(p[2] - BLUE[2]) < 12:
                bluish += 1
            else:
                other += 1
    total = whiteish + bluish + other
    print('sampled : %d px -> white %d (%.2f%%) blue %d (%.2f%%) antialias/other %d (%.2f%%)'
          % (total, whiteish, 100.0 * whiteish / total, bluish,
             100.0 * bluish / total, other, 100.0 * other / total))
    if whiteish == 0:
        problems.append('no white pixels -> triangle missing')
    if bluish == 0:
        problems.append('no blue pixels -> background missing')
    # a 5:6 triangle of ~392x470 is about 92k px out of 1.05M -> ~9%
    if not (3.0 < 100.0 * whiteish / total < 25.0):
        problems.append('white area %.2f%% out of expected range'
                        % (100.0 * whiteish / total))

    if problems:
        print('\nFAIL:')
        for p in problems:
            print('  - %s' % p)
        return 1

    print('\nOK: 1024x1024, PNG color type 2 (no alpha), fully opaque, '
          'blue bg + white triangle.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
