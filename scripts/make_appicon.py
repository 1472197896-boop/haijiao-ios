#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Generate the iOS app icon: 1024x1024 opaque PNG.

Requirements (checked by scripts/check_appicon.py afterwards):
  * exactly 1024 x 1024
  * PNG, 8 bit, color type 2 (truecolor RGB) -> NO alpha channel
    (iOS app icons must be opaque)

Design, mirrors the Android launcher icon of haijiao-android:
  * background  : #1A5FB4 deep blue, same value as
                  app/src/main/res/drawable/ic_launcher_background.xml
  * foreground  : white play triangle, same proportions as the Android
                  vector path "M42,36 L72,54 L42,72" (w:h = 30:36 = 5:6)

Background is FULL BLEED on purpose: iOS applies its own squircle mask to the
1024 master image when it installs the icon.  Baking rounded corners into the
artwork would produce a visible "double rounded corner" artifact, and the
pixels outside the iOS mask would still be visible on the home screen.
The iOS squircle corner radius is ~22.37% of the edge (223 px at 1024),
so the artwork is a solid blue square and the system rounds it.

Only the Python standard library is used (zlib + struct) -> no Pillow / numpy
needed on the build machine.

Usage:  python3 scripts/make_appicon.py [output.png]
"""

import os
import struct
import sys
import zlib

SIZE = 1024
BG = (0x1A, 0x5F, 0xB4)   # deep blue, matches Android #1A5FB4
FG = (0xFF, 0xFF, 0xFF)   # white play triangle

# Play triangle: width:height == 30:36 == 5:6, exactly like the Android vector.
TRI_W = 392.0
TRI_H = 470.0
TRI = (
    (512.0 - TRI_W / 2.0, 512.0 - TRI_H / 2.0),   # top-left
    (512.0 + TRI_W / 2.0, 512.0),                # right tip
    (512.0 - TRI_W / 2.0, 512.0 + TRI_H / 2.0),   # bottom-left
)

SS = 3  # 3x3 supersampling -> smooth edges while staying fully opaque


def write_png(path, w, h, rgb_rows):
    """Write an 8-bit truecolor (color type 2) PNG. No alpha channel."""
    raw = b''.join(b'\x00' + row for row in rgb_rows)

    def chunk(tag, data):
        return (struct.pack('>I', len(data)) + tag + data +
                struct.pack('>I', zlib.crc32(tag + data) & 0xffffffff))

    png = b'\x89PNG\r\n\x1a\n'
    # IHDR: w, h, bit depth 8, colour type 2, compression 0, filter 0, interlace 0
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(raw, 9))
    png += chunk(b'IEND', b'')
    with open(path, 'wb') as f:
        f.write(png)
    return len(png)


def edge(px, py, ax, ay, bx, by):
    return (px - bx) * (ay - by) - (ax - bx) * (py - by)


def in_triangle(px, py, tri):
    (ax, ay), (bx, by), (cx, cy) = tri
    d1 = edge(px, py, ax, ay, bx, by)
    d2 = edge(px, py, bx, by, cx, cy)
    d3 = edge(px, py, cx, cy, ax, ay)
    neg = (d1 < 0) or (d2 < 0) or (d3 < 0)
    pos = (d1 > 0) or (d2 > 0) or (d3 > 0)
    return not (neg and pos)


def render():
    """Return a list of SIZE rows, each row = 3*SIZE bytes of RGB."""
    br, bgc, bb = BG
    fr, fgc, fb = FG
    rows = []
    xs = [p[0] for p in TRI]
    ys = [p[1] for p in TRI]
    tx0 = max(0, int(min(xs)) - 1)
    tx1 = min(SIZE, int(max(xs)) + 2)
    ty0 = max(0, int(min(ys)) - 1)
    ty1 = min(SIZE, int(max(ys)) + 2)
    step = 1.0 / SS
    n_samples = SS * SS

    for y in range(SIZE):
        row = bytearray(bytes((br, bgc, bb)) * SIZE)
        if ty0 <= y < ty1:
            for x in range(tx0, tx1):
                hits = 0
                for sy in range(SS):
                    py = y + (sy + 0.5) * step
                    for sx in range(SS):
                        px = x + (sx + 0.5) * step
                        if in_triangle(px, py, TRI):
                            hits += 1
                if not hits:
                    continue
                f = hits / float(n_samples)
                i = x * 3
                row[i] = int(round(br + (fr - br) * f))
                row[i + 1] = int(round(bgc + (fgc - bgc) * f))
                row[i + 2] = int(round(bb + (fb - bb) * f))
        rows.append(bytes(row))
    return rows


def main():
    default = os.path.join(
        os.path.dirname(os.path.abspath(__file__)), '..',
        'HaiJiaoPlayer', 'Resources', 'Assets.xcassets',
        'AppIcon.appiconset', 'AppIcon-1024.png')
    out = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else default)
    d = os.path.dirname(out)
    if d and not os.path.isdir(d):
        os.makedirs(d)
    rows = render()
    n = write_png(out, SIZE, SIZE, rows)
    print('wrote %s (%d bytes)' % (out, n))


if __name__ == '__main__':
    main()
