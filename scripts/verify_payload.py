#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Verify the built unsigned iOS Payload zip.

Checks:
  1. zip contains Payload/HaiJiaoPlayer.app/ and its Info.plist
  2. Info.plist has CFBundleIcons / CFBundleIconFiles (icon wired up)
  3. the bundle contains Assets.car (actool compiled the app icon)
  4. the main executable is a Mach-O arm64 binary
  5. Info.plist ATS exception domains survived the build

Usage: python3 scripts/verify_payload.py <payload.zip> [<app.zip>]
"""

import plistlib
import re
import struct
import sys
import zipfile

problems = []


def mach_arch(data):
    """Return the cputype name of a Mach-O header (fat or thin)."""
    if data[:4] == b'\xca\xfe\xba\xbe':
        # fat binary (big endian)
        nfat = struct.unpack('>I', data[4:8])[0]
        archs = []
        off = 8
        for _ in range(nfat):
            cputype, _cpusub, _off, _size, _align = struct.unpack('>IIIII', data[off:off + 20])
            archs.append(cputype)
            off += 20
        names = {12: 'arm', 0x100000c: 'arm64', 7: 'x86', 0x1000007: 'x86_64'}
        return ['fat:' + ','.join(names.get(a, hex(a)) for a in archs)]
    magic = struct.unpack('<I', data[:4])[0]
    names = {12: 'arm', 0x100000c: 'arm64', 7: 'x86', 0x1000007: 'x86_64'}
    if magic in (0xfeedface, 0xfeedfacf):
        cputype = struct.unpack('<I', data[4:8])[0]
        return [names.get(cputype, hex(cputype))]
    return ['unknown magic %08x' % magic]


def main():
    path = sys.argv[1]
    print('=== payload zip: %s ===' % path)
    z = zipfile.ZipFile(path)
    names = z.namelist()

    app_entries = [n for n in names if n.startswith('Payload/HaiJiaoPlayer.app/')]
    if not app_entries:
        problems.append('no Payload/HaiJiaoPlayer.app/ entries')
    print('1) Payload/HaiJiaoPlayer.app/ entries: %d' % len(app_entries))

    info_name = 'Payload/HaiJiaoPlayer.app/Info.plist'
    if info_name not in names:
        problems.append('missing %s' % info_name)
        print('FAIL: no Info.plist')
        return 1
    plist = plistlib.loads(z.read(info_name))
    print('   Info.plist present (%d bytes)' % len(z.read(info_name)))

    print('2) icon keys:')
    cbi = plist.get('CFBundleIcons')
    cif = plist.get('CFBundleIconFiles')
    print('   CFBundleIcons      = %s' % cbi)
    print('   CFBundleIconFiles  = %s' % cif)
    if not cbi and not cif:
        problems.append('Info.plist has neither CFBundleIcons nor CFBundleIconFiles')
    if cif and 'AppIcon' not in cif:
        problems.append('CFBundleIconFiles does not mention AppIcon')

    print('3) Assets.car:')
    car = [n for n in names if n.endswith('/Assets.car')]
    if car:
        for c in car:
            print('   FOUND %s (%d bytes)' % (c, z.getinfo(c).file_size))
    else:
        problems.append('no Assets.car in bundle')
        print('   MISSING')

    # loose icon pngs (actool "include all app icon assets" mode)
    loose = [n for n in names if re.search(r'AppIcon.*\.png$', n)]
    print('   loose icon PNGs: %s' % (loose if loose else 'none'))

    print('4) executable:')
    exe_name = 'Payload/HaiJiaoPlayer.app/HaiJiaoPlayer'
    if exe_name not in names:
        cands = [n for n in names
                 if n.startswith('Payload/HaiJiaoPlayer.app/') and '/' not in n[len('Payload/HaiJiaoPlayer.app/'):]
                 and not n.endswith(('.plist', '.png', '.car', '.nib', '.strings', '.lproj'))]
        print('   candidates: %s' % cands)
        if cands:
            exe_name = cands[0]
        else:
            problems.append('cannot find main executable')
            exe_name = None
    if exe_name:
        data = z.read(exe_name)
        arch = mach_arch(data)
        print('   %s -> %s (%d bytes)' % (exe_name, arch, len(data)))
        if arch != ['arm64']:
            problems.append('executable arch %s != arm64' % arch)

    print('5) ATS:')
    ats = plist.get('NSAppTransportSecurity', {})
    exc = list(ats.get('NSExceptionDomains', {}).keys())
    print('   NSExceptionDomains = %s' % exc)
    if '192.168.8.210' not in exc:
        problems.append('ATS exception domain 192.168.8.210 missing')

    print('   CFBundleIdentifier = %s' % plist.get('CFBundleIdentifier'))
    print('   CFBundleExecutable = %s' % plist.get('CFBundleExecutable'))
    print('   CFBundleDisplayName = %s' % plist.get('CFBundleDisplayName'))

    print('\n=== all entries ===')
    for n in sorted(names):
        print('   %-60s %d' % (n, z.getinfo(n).file_size))

    if problems:
        print('\nFAIL:')
        for p in problems:
            print('  - %s' % p)
        return 1
    print('\nOK: Payload zip verified '
          '(Info.plist + CFBundleIcons + Assets.car + arm64 executable + ATS)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
