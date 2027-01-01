#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Decode an actool-produced PNG and verify it really contains our icon.

actool emits "optimised" PNGs that carry Apple's proprietary `CgBI` chunk:
  * the IDAT payload is a RAW deflate stream (no zlib header), so plain
    zlib.decompress() fails
  * the pixels are stored as BGRA (premultiplied)

This script decodes that format, reports the dominant colours and writes a
plain, standards-compliant PNG next to the input so it can be eyeballed.

Usage: python3 scripts/check_built_icon.py <file.png> [out.png]
"""

import struct
import sys
import zlib


def chunks(data):
    assert data[:8] == b'\x89PNG\r\n\x1a\n', 'not a PNG'
    pos = 8
    out = []
    while pos + 8 <= len(data):
        (ln,) = struct.unpack('>I', data[pos:pos + 4])
        tag = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + ln]
        out.append((tag, body))
        pos += 12 + ln
    return out


def unfilter(raw, h, stride, bpp):
    out = bytearray()
    prev = bytearray(stride)
    i = 0
    for _ in range(h):
        ft = raw[i]
        i += 1
        line = bytearray(raw[i:i + stride])
        i += stride
        if ft == 1:
            for x in range(bpp, stride):
                line[x] = (line[x] + line[x - bpp]) & 255
        elif ft == 2:
            for x in range(stride):
                line[x] = (line[x] + prev[x]) & 255
        elif ft == 3:
            for x in range(stride):
                a = line[x - bpp] if x >= bpp else 0
                line[x] = (line[x] + ((a + prev[x]) >> 1)) & 255
        elif ft == 4:
            for x in range(stride):
                a = line[x - bpp] if x >= bpp else 0
                b = prev[x]
                c = prev[x - bpp] if x >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[x] = (line[x] + pr) & 255
        out += line
        prev = line
    return bytes(out)


def write_png(path, w, h, rgb_rows):
    raw = b''.join(b'\x00' + r for r in rgb_rows)

    def chunk(tag, data):
        return (struct.pack('>I', len(data)) + tag + data +
                struct.pack('>I', zlib.crc32(tag + data) & 0xffffffff))

    png = b'\x89PNG\r\n\x1a\n'
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(raw, 9))
    png += chunk(b'IEND', b'')
    with open(path, 'wb') as f:
        f.write(png)


def main():
    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) > 2 else src.replace('.png', '_decoded.png')
    data = open(src, 'rb').read()
    cs = chunks(data)
    tags = [t.decode('latin1') for t, _ in cs]
    print('file  : %s' % src)
    print('chunks: %s' % ', '.join(tags))

    ihdr = [b for t, b in cs if t == b'IHDR'][0]
    w, h, depth, ct = struct.unpack('>IIBB', ihdr[:10])
    print('IHDR  : %dx%d depth=%d color_type=%d' % (w, h, depth, ct))

    idat = b''.join(b for t, b in cs if t == b'IDAT')
    cgbi = b'CgBI' in [t for t, _ in cs]
    if cgbi:
        print('       -> Apple CgBI (optimised) PNG: IDAT is RAW deflate')
        raw = zlib.decompressobj(-15).decompress(idat)
    else:
        raw = zlib.decompress(idat)

    bpp = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(ct, 4)
    stride = w * bpp
    px = unfilter(raw, h, stride, bpp)

    rows = []
    blues = whites = 0
    for y in range(h):
        row = bytearray()
        for x in range(w):
            o = y * stride + x * bpp
            if ct == 6 and cgbi:          # BGRA -> RGB
                b, g, r, a = px[o], px[o + 1], px[o + 2], px[o + 3]
            elif ct == 6:                 # RGBA
                r, g, b, a = px[o], px[o + 1], px[o + 2], px[o + 3]
            else:                         # RGB
                r, g, b = px[o], px[o + 1], px[o + 2]
            row += bytes((r, g, b))
            if r > 200 and g > 200 and b > 200:
                whites += 1
            elif abs(r - 0x1A) < 25 and abs(g - 0x5F) < 25 and abs(b - 0xB4) < 25:
                blues += 1
        rows.append(bytes(row))

    total = w * h
    print('colours: blue %d (%.1f%%)  white %d (%.1f%%)'
          % (blues, 100.0 * blues / total, whites, 100.0 * whites / total))
    print('corner px: %s   centre px: %s'
          % (tuple(rows[0][0:3]), tuple(rows[h // 2][(w // 2) * 3:(w // 2) * 3 + 3])))

    write_png(dst, w, h, rows)
    print('decoded -> %s' % dst)

    ok = blues > total * 0.3 and whites > total * 0.02
    print('\n%s' % ('OK: icon artwork (blue bg + white triangle) is present'
                    if ok else 'FAIL: expected blue background + white triangle'))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
