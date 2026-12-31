#!/usr/bin/env python3
"""Fail-closed layout check for the dual-system sheng macOS rebuild.

Verifies that the build geometry, the Data size and the patched UFS driver all
target the measured `unixnu` (sda30) partition and never the Android `userdata`
(sda29) partition. Run BEFORE packaging and again AFTER the root image exists
(pass --root-image-bytes with the real value from userdata-root.json).

Measured on this target device with TWRP (4096-byte LBAs):
  sda29 userdata : 3094592 .. 60427007   (Android data, MUST NOT be touched)
  sda30 unixnu   : 60427008 .. 128584447 (macOS, exactly 260 GiB)
"""
import argparse
import json
import re
import sys
from pathlib import Path

DEVICE = Path(__file__).resolve().parents[1]
BOARD = DEVICE / 'board.toml'
ROOT_LAYOUT = DEVICE / 'drivers' / 'ShengUfs' / 'RootLayout.h'

ANDROID_FIRST, ANDROID_LAST = 3094592, 60427007
UNIXNU_FIRST, UNIXNU_LAST = 60427008, 128584447
LBA_BYTES = 4096
GIB, MIB = 1024 ** 3, 1024 ** 2
RESERVE_MIB = 1024                 # NativeUfs kDefaultReserveMiB / log-reserve
RESERVE_BLOCKS = RESERVE_MIB * 256  # 4096-byte blocks
GUARD_BLOCKS = 1024               # NativeUfs keeps the store 4 MiB from the root image
EXPECTED_DATA_GIB = 241           # 260 GiB unixnu: root + 1 GiB reserve + 241 GiB Data + margin


def fail(message):
    raise SystemExit(f'FAIL: {message}')


def board_data():
    text = BOARD.read_text(encoding='utf-8')
    try:
        import tomllib
        return tomllib.loads(text), text
    except ModuleNotFoundError:
        return None, text


def number(text, pattern, label):
    match = re.search(pattern, text)
    if not match:
        fail(f'cannot read {label} from board.toml')
    return int(match.group(1))


def store_blocks(pages):
    """NativeRamBlock overlay: 1 header + bitmap + data blocks (packed_ramdisk)."""
    return 1 + (pages + 8 * 4096 - 1) // (8 * 4096) + pages


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root-image-bytes', type=int, default=17 * GIB,
                        help='root image size; default 17 GiB conservative bound. '
                             'After the build pass the real image_bytes from userdata-root.json')
    parser.add_argument('--report', type=Path, help='write a JSON report here')
    args = parser.parse_args()

    data, text = board_data()
    if data:
        geom = data['userdata']
        first, last = int(geom['first_lba']), int(geom['last_lba'])
        lba_bytes = int(geom.get('lba_bytes', 4096))
        runtime = data['os_overrides']['macos-27.3-26C5035r']['payload']['runtime']
        data_gib = int(runtime['data_gib'])
    else:
        first = number(text, r'\["userdata"\][\s\S]*?"first_lba"\s*=\s*(\d+)', 'first_lba')
        last = number(text, r'\["userdata"\][\s\S]*?"last_lba"\s*=\s*(\d+)', 'last_lba')
        lba_bytes = number(text, r'\["userdata"\][\s\S]*?"lba_bytes"\s*=\s*(\d+)', 'lba_bytes')
        data_gib = number(text, r'\["os_overrides"\."macos-27\.3-26C5035r"\."payload"\."runtime"\][\s\S]*?"data_gib"\s*=\s*(\d+)', 'data_gib')

    if (first, last, lba_bytes) != (UNIXNU_FIRST, UNIXNU_LAST, LBA_BYTES):
        fail(f'board.toml [userdata] geometry is {(first, last, lba_bytes)}, '
             f'expected {(UNIXNU_FIRST, UNIXNU_LAST, LBA_BYTES)}')
    if first <= ANDROID_LAST:
        fail('macOS geometry overlaps Android userdata (sda29)')
    if first != ANDROID_LAST + 1:
        fail('macOS geometry is not immediately adjacent to Android userdata')
    if data_gib != EXPECTED_DATA_GIB:
        fail(f'macOS data_gib is {data_gib}, expected {EXPECTED_DATA_GIB}')

    if not ROOT_LAYOUT.is_file():
        fail('drivers/ShengUfs/RootLayout.h is missing (submodules not checked out)')
    driver = ROOT_LAYOUT.read_text(encoding='utf-8')
    match = re.search(r'static const char wanted\[\]\s*=\s*"([a-z0-9_-]+)"', driver)
    if not match:
        fail('cannot find wanted[] in RootLayout.h')
    if match.group(1) != 'unixnu':
        fail(f'UFS driver targets GPT name "{match.group(1)}", expected "unixnu"; '
             'run scripts/apply-dualboot-patch.py')

    partition = last - first + 1
    image_blocks = (args.root_image_bytes + 4095) // 4096
    pages = data_gib * GIB // 4096
    blocks = store_blocks(pages)
    # native_ufs_store_open() checks, verbatim
    if blocks > partition - RESERVE_BLOCKS:
        fail('Data store is larger than the partition minus the log reserve')
    if partition - blocks - RESERVE_BLOCKS < image_blocks + GUARD_BLOCKS:
        fail('Data store overlaps the root image + 4 MiB guard')
    store_first = last + 1 - RESERVE_BLOCKS - blocks
    store_last = store_first + blocks - 1
    if not (first <= store_first <= store_last <= last):
        fail('Data store window is outside the unixnu partition')
    if store_first <= ANDROID_LAST:
        fail('Data store window reaches into Android userdata')

    report = {
        'status': 'OK',
        'target_gpt_name': 'unixnu',
        'target_block_device': 'sda30',
        'android_userdata_lba': [ANDROID_FIRST, ANDROID_LAST],
        'macos_unixnu_lba': [first, last],
        'macos_partition_bytes': partition * LBA_BYTES,
        'macos_partition_gib': partition * LBA_BYTES / GIB,
        'data_gib': data_gib,
        'data_store_lba': [store_first, store_last],
        'data_store_blocks': blocks,
        'log_reserve_blocks': RESERVE_BLOCKS,
        'root_image_bytes_assumed': args.root_image_bytes,
        'root_image_blocks': image_blocks,
        'gap_above_root_image_blocks': store_first - (first + image_blocks),
        'driver_wanted': match.group(1),
        'flash_command_in_userdata_root_json': 'fastboot flash userdata ... (HARDCODED - DO NOT USE)',
    }
    print(json.dumps(report, indent=2))
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2) + '\n', encoding='utf-8')
        print(f'check-dualboot-layout: report written to {args.report}')
    print('check-dualboot-layout: OK')


if __name__ == '__main__':
    main()
