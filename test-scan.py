#!/usr/bin/env python3
"""Functional test: scan_boot_area.py against a synthetic Orange Pi-style vendor
image, plus a Gate-A round-trip through edk2-a733's mkpackage.py package builder.
Run from the repository root:  python3 scripts/test-scan.py
SPDX-License-Identifier: MIT
"""
import hashlib
import importlib.util
import os
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SECTOR = 512
BOOT0_SECTOR, BOOT0_LEN = 16, 0x3A000
PKG_SECTOR = 32800

# --- build a synthetic boot0 (eGON.BT0 header) ---
boot0 = bytearray(BOOT0_LEN)
boot0[4:12] = b'eGON.BT0'
struct.pack_into('<I', boot0, 0x10, BOOT0_LEN)

# --- build a valid toc1 package through edk2-a733's mkpackage.py ---
MKPKG = os.path.join(os.path.dirname(HERE), '.work', 'src', 'edk2-a733',
                     'tools', 'spi-release', 'mkpackage.py')
if not os.path.isfile(MKPKG):
    MKPKG = os.environ.get('MKPACKAGE', '')
if not os.path.isfile(MKPKG):
    print('mkpackage.py not found (run scripts/20-edk2.sh first, or set MKPACKAGE): '
          'skipping the Gate A round-trip')
    sys.exit(0)
spec = importlib.util.spec_from_file_location('mkpackage', MKPKG)
mk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mk)
header = bytearray(0x40)
header[0:13] = b'sunxi-package'
struct.pack_into('<I', header, 16, mk.PKG_MAGIC)
items = []
off = 0x800
for name, data in (('u-boot', os.urandom(0x10000)), ('monitor', os.urandom(0x8000)),
                   ('scp', os.urandom(0x800))):
    entry = bytearray(0x170)
    entry[0:len(name)] = name.encode()
    items.append((name, bytes(entry), data))
pkg = mk.build_package(bytes(header), items)

# --- synthetic vendor image: MBR (with two partitions), boot0, package ---
img = bytearray(70 * 1024 * 1024)
img[510:512] = b'\x55\xaa'
for i, (ptype, start, nsec) in enumerate(((0x83, 65536, 4096), (0x0c, 131072, 4096))):
    e = 446 + 16 * i
    img[e + 4] = ptype
    struct.pack_into('<I', img, e + 8, start)
    struct.pack_into('<I', img, e + 12, nsec)
img[BOOT0_SECTOR * SECTOR: BOOT0_SECTOR * SECTOR + len(boot0)] = boot0
img[PKG_SECTOR * SECTOR: PKG_SECTOR * SECTOR + len(pkg)] = pkg

TMP = '/tmp/synthtest.img'
open(TMP, 'wb').write(img)

# --- run the scanner ---
out = subprocess.run([sys.executable, os.path.join(HERE, 'scan_boot_area.py'), TMP],
                     capture_output=True, text=True)
print(out.stderr.strip())
assert out.returncode == 0, out.stderr
res = dict(line.split('=') for line in out.stdout.splitlines())
assert res['BOOT0_SECTOR'] == str(BOOT0_SECTOR), res
assert res['PACKAGE_SECTOR'] == str(PKG_SECTOR), res
assert res['BOOT0_SHA256'] == hashlib.sha256(bytes(boot0)).hexdigest(), res
assert res['PACKAGE_SIZE'] == str(len(pkg)), res
print('scan_boot_area.py: PASS (boot0 @ %s, package @ %s)' %
      (res['BOOT0_SECTOR'], res['PACKAGE_SECTOR']))

# --- extract the package like 30-vendor-blobs.sh does, then Gate A ---
raw = open(TMP, 'rb').read()
nsec = (int(res['PACKAGE_SIZE']) + 511) // 512
extracted = raw[PKG_SECTOR * SECTOR: PKG_SECTOR * SECTOR + nsec * SECTOR][:int(res['PACKAGE_SIZE'])]
assert extracted == pkg, 'dd-extracted package differs'
hdr, items2, valid, stored = mk.parse_package(extracted)
rebuilt = mk.build_package(hdr, items2)
assert rebuilt == extracted[:valid], 'Gate A: package does not rebuild byte for byte'
print('mkpackage Gate A round-trip: PASS (%d bytes, add_sum %#x)' % (valid, stored))

# --- grub.cfg templating like 50-image.sh does ---
DISK_ID = 'a733b001'
cfg = open(os.path.join(HERE, 'chroot/grub.cfg')).read()
templated = cfg.replace('@ROOT_PARTUUID@', DISK_ID + '-02').replace('@EXTRA_ARGS@', 'quiet')
assert '@' not in templated, 'unfilled placeholder in grub.cfg'
assert 'set a733_root="a733b001-02"' in templated
assert '/vmlinuz-6.18.65-a733' in templated and '/dtb/sun60i-a733-orangepi-4-pro.dtb' in templated
print('grub.cfg templating: PASS')

os.unlink(TMP)
print('ALL TESTS PASSED')
