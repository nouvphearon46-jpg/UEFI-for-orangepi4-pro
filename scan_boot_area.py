#!/usr/bin/env python3
"""
scan_boot_area.py — locate boot0 and the toc1 boot package in an Orange Pi
vendor image, and report where to write them on a new card.

The Allwinner A733 boot chain on SD (same conventions edk2-a733
tools/sdcard-maker/a733-make-card works with):
  * boot0     — eGON.BT0 header on a sector boundary (8 KiB, sector 16 on
                every Orange Pi A733 image seen so far; the boot ROM looks
                there first).
  * boot package ("toc1", sunxi-package format) — the image boot0 loads next;
                it contains the u-boot slot (which we replace with EDK2), the
                BL31/monitor and the SCP firmware.

Usage:
  scan_boot_area.py <vendor-image.img> [--debugfs-extract <output.fex>]

Prints shell-evaluable results:
  BOOT0_SECTOR=<n>  BOOT0_SIZE=<n>  BOOT0_SHA256=<hex>
  PACKAGE_SECTOR=<n>  PACKAGE_SIZE=<n>
and, if a boot package is only present inside the vendor image's Linux
rootfs (as /usr/lib/linux-u-boot-*/boot_package*.fex) and --debugfs-extract
is given, extracts it to that path and prints PACKAGE_SECTOR=32800 (the
sector the Orange Pi A733 boot0 family loads the package from, as seen on
the Zero 3W / Zero 4 images).

Copyright (c) 2026 opi4pro-cleanos contributors. SPDX-License-Identifier: MIT
Written for this project; format facts verified against by-ai-for-ai/edk2-a733.
"""
import argparse
import hashlib
import os
import shutil
import struct
import subprocess
import sys

SECTOR = 512
SCAN_BYTES = 64 * 1024 * 1024          # boot0 and the package live in the first 64 MB
DEFAULT_PACKAGE_SECTOR = 32800         # Zero 3W / Zero 4 images: where their boot0 loads the package


def sha256_blob(blob):
    return hashlib.sha256(blob).hexdigest()


def mbr_partitions(head):
    out = []
    for i in range(4):
        p = struct.unpack_from('<BBBBBBBBII', head, 446 + 16 * i)
        if p[4] != 0:
            out.append((p[4], p[8], p[9]))       # (type, start_sector, sectors)
    return out


def read_head(path):
    with open(path, 'rb') as f:
        head = f.read(min(os.path.getsize(path), SCAN_BYTES))
    if len(head) < SECTOR:
        sys.exit('scan_boot_area: vendor image is too small')
    if head[510:512] != b'\x55\xaa':
        sys.exit('scan_boot_area: no MBR boot signature in the vendor image')
    return head


def find_boot0(head):
    """Every eGON.BT0 header on a sector boundary; prefer sector 16 (8 KB)."""
    best = None
    for off in range(0, len(head) - SECTOR, SECTOR):
        if head[off + 4:off + 12] != b'eGON.BT0':
            continue
        length = struct.unpack_from('<I', head, off + 0x10)[0]
        if not 0x4000 <= length <= 0x100000 or off + length > len(head):
            continue
        cand = (off // SECTOR, length)
        if best is None or cand[0] == 16:
            best = cand
    return best


def find_package(head):
    """The first 'sunxi-package' on a sector boundary inside the reserved area (sectors 1..65535)."""
    for off in range(SECTOR, min(len(head) - SECTOR, 65536 * SECTOR), SECTOR):
        if head[off:off + 13] == b'sunxi-package':
            magic, stored, _ser, _st, n, valid = struct.unpack_from('<IIIIII', head, off + 16)
            if magic == 0x89119800 and 0 < valid <= 0xF00000:
                return off // SECTOR, valid
    return None, None


def extract_from_rootfs(path, out):
    """debugfs-read /usr/lib/linux-u-boot-*/boot_package*.fex out of the vendor image's ext filesystems."""
    debugfs = shutil.which('debugfs') or ('/usr/sbin/debugfs' if os.path.exists('/usr/sbin/debugfs') else None)
    if not debugfs:
        return False
    head = read_head(path)
    ext_parts = [p for p in mbr_partitions(head) if p[0] == 0x83]
    for _type, start, _size in ext_parts:
        src = f'{path}?offset={start * SECTOR}'
        for name in ('boot_package_a733_nvme.fex', 'boot_package.fex'):
            subprocess.run([debugfs, '-R', f'dump /usr/lib/linux-u-boot-*/{name} {out}', src],
                           capture_output=True)
            if os.path.exists(out) and open(out, 'rb').read(13) == b'sunxi-package':
                return True
    return False


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[1])
    ap.add_argument('image')
    ap.add_argument('--debugfs-extract', metavar='FILE')
    args = ap.parse_args()

    head = read_head(args.image)
    results = []
    boot0 = find_boot0(head)
    if boot0 is None:
        sys.exit('scan_boot_area: no eGON.BT0 (boot0) found in the first 64 MB — is this an Allwinner image?')
    boot0_sector, boot0_size = boot0
    boot0_blob = head[boot0_sector * SECTOR: boot0_sector * SECTOR + boot0_size]
    results.append(f'BOOT0_SECTOR={boot0_sector}')
    results.append(f'BOOT0_SIZE={boot0_size}')
    results.append(f'BOOT0_SHA256={sha256_blob(boot0_blob)}')

    pkg_sector, pkg_size = find_package(head)
    if pkg_sector is None and args.debugfs_extract:
        if extract_from_rootfs(args.image, args.debugfs_extract):
            pkg = open(args.debugfs_extract, 'rb').read()
            pkg_sector, pkg_size = DEFAULT_PACKAGE_SECTOR, len(pkg)
    if pkg_sector is None:
        sys.exit('scan_boot_area: no sunxi-package boot package found in the reserved area '
                 'or in the vendor rootfs (/usr/lib/linux-u-boot-*/boot_package*.fex)')
    results.append(f'PACKAGE_SECTOR={pkg_sector}')
    results.append(f'PACKAGE_SIZE={pkg_size}')

    parts = mbr_partitions(head)
    starts = ', '.join(f'type {t:#04x} @ sector {s}' for t, s, _n in parts)
    print('# vendor image partitions: ' + (starts or 'none'), file=sys.stderr)
    for line in results:
        print(line)


if __name__ == '__main__':
    main()
