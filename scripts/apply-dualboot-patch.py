#!/usr/bin/env python3
"""Point the pinned ShengUfs driver at the dual-system "unixnu" GPT partition.

Run from the device repository root after `git submodule update --init --recursive`.

Why: UniXNU-sheng v1.1.2 pins ShengUfs d9cdb02ce0f9a601224612cbbc791dc71c101801,
whose RootLayout.h::findRootLayout() hardcodes `wanted[] = "userdata"` and reads the
root manifest from that GPT entry. On this tablet "userdata" (sda29) is Android data
and "unixnu" (sda30) is macOS, so an unpatched build would read (and later write the
persistent Data store) in the Android partition. The driver has NO
`native-ufs-partition` boot argument in this pinned revision.

This is the ONLY source change. It is idempotent and refuses to run on unexpected
input instead of silently doing nothing.
"""
import argparse
import re
import sys
from pathlib import Path

DEVICE = Path(__file__).resolve().parents[1]
ROOT_LAYOUT = DEVICE / 'drivers' / 'ShengUfs' / 'RootLayout.h'

OLD = 'static const char wanted[] = "userdata";'
NEW = 'static const char wanted[] = "unixnu";   // dual-system sda30; sda29/userdata is Android'


def read():
    if not ROOT_LAYOUT.is_file():
        raise SystemExit(
            'FAIL: drivers/ShengUfs/RootLayout.h is missing. '
            'Run `git submodule update --init --recursive` first.'
        )
    return ROOT_LAYOUT.read_text(encoding='utf-8')


def apply():
    text = read()
    if NEW in text:
        print('apply-dualboot-patch: already applied, nothing to do')
        return
    count = text.count(OLD)
    if count != 1:
        raise SystemExit(f'FAIL: expected exactly 1 {OLD!r}, found {count}; refusing to guess')
    ROOT_LAYOUT.write_text(text.replace(OLD, NEW), encoding='utf-8')
    print(f'apply-dualboot-patch: {ROOT_LAYOUT.relative_to(DEVICE)} -> wanted[] = "unixnu"')


def verify():
    text = read()
    match = re.search(r'static const char wanted\[\]\s*=\s*"([a-z0-9_-]+)"', text)
    if not match:
        raise SystemExit('FAIL: cannot find wanted[] in RootLayout.h')
    name = match.group(1)
    print(f'apply-dualboot-patch: wanted[] = "{name}"')
    if name != 'unixnu':
        raise SystemExit(f'FAIL: driver still targets "{name}", expected "unixnu"')
    if 'native-ufs-partition' in text:
        raise SystemExit('FAIL: unexpected native-ufs-partition code in pinned driver')
    print('apply-dualboot-patch: OK')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verify', action='store_true', help='check only, do not modify')
    args = parser.parse_args()
    verify() if args.verify else apply()
    if not args.verify:
        verify()
