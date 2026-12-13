#!/usr/bin/env bash
# 30-vendor-blobs.sh — take boot0, BL31 (ATF) and the SCP firmware out of an
# official Orange Pi 4 Pro image, and rebuild the A733 boot package (toc1) with
# our freshly built EDK2 firmware in its 'u-boot' slot.
#
# Allwinner's boot0, BL31 and SCP firmware are proprietary SoC boot blobs:
# they have no source upstream (ARM Trusted Firmware has no sun60iw2 port),
# every A733 system needs them, and they cannot be redistributed by a third
# party — which is why they are extracted from YOUR copy of Orange Pi's own
# public image at build time, exactly like the edk2-a733 project does.
#
# Required input — one of:
#   * a raw image in vendor-image/ of this repository (Orangepi4pro_*.img or
#     its .7z / .img.xz archive), or
#   * VENDOR_IMAGE_URL in the environment (GitHub Actions variable or
#     workflow_dispatch input) pointing at the same kind of file.
#   Orange Pi publishes the images on http://www.orangepi.org → Orange Pi 4 Pro
#   → Downloads (Ubuntu or Debian, 1.0.6 / 1.1.0).
#
# Output in $OUT: boot0.bin, boot_package.fex (EDK2 inside), boot-area.env
# (sectors and sizes for 50-image.sh), vendor-report.txt.
# SPDX-License-Identifier: MIT
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=common.sh
source "$HERE/common.sh"

[[ -f $OUT/ORANGEPI4PRO_EFI.fd ]] || die "run 20-edk2.sh first (ORANGEPI4PRO_EFI.fd missing)"

# ---------- 1. resolve the vendor image ----------
VENDOR=""
for f in "$REPO_ROOT"/vendor-image/*; do
    [[ -f $f ]] || continue
    case "$f" in *.img|*.7z|*.xz|*.zip) VENDOR="$f"; break ;; esac
done
if [[ -z $VENDOR && -n ${VENDOR_IMAGE_URL:-} ]]; then
    mkdir -p "$WORK/vendor-dl"
    dest="$WORK/vendor-dl/$(basename "${VENDOR_IMAGE_URL%%\?*}")"
    log "downloading the Orange Pi image (a few GB, be patient)"
    curl -fL --retry 3 -o "$dest" "$VENDOR_IMAGE_URL" || die "could not download VENDOR_IMAGE_URL"
    VENDOR="$dest"
fi
[[ -n $VENDOR ]] || die "no Orange Pi vendor image found.
Put Orangepi4pro_*.img (or its .7z/.img.xz) into vendor-image/ of this repository, or set
the VENDOR_IMAGE_URL repository variable / workflow input to a direct link of it.
Get it from http://www.orangepi.org → Orange Pi 4 Pro → Downloads (Ubuntu or Debian, 1.0.6 or 1.1.0)."

# ---------- 2. decompress if needed ----------
RAW="$WORK/vendor-dl/vendor.img"
case "$VENDOR" in
    *.img)      RAW="$VENDOR" ;;
    *.7z)      log "unpacking .7z";      7z x -y -o"$WORK/vendor-dl" "$VENDOR" >/dev/null
                RAW=$(find "$WORK/vendor-dl" -name '*.img' | head -1) ;;
    *.img.xz)  log "unpacking .img.xz";  xz -dk -c "$VENDOR" > "$WORK/vendor-dl/vendor.img" ;;
    *.xz)      log "unpacking .xz";       xz -dk -c "$VENDOR" > "$WORK/vendor-dl/vendor.img" ;;
    *.zip)     log "unpacking .zip";     unzip -o -q -d "$WORK/vendor-dl" "$VENDOR"
                RAW=$(find "$WORK/vendor-dl" -name '*.img' | head -1) ;;
    *)         die "unrecognized vendor image file: $VENDOR" ;;
esac
[[ -f $RAW ]] || die "no raw .img after unpacking $VENDOR"
log "vendor image: $RAW ($(du -h "$RAW" | cut -f1))"

# ---------- 3. find boot0 + the boot package in it ----------
SCAN=$(python3 "$HERE/scan_boot_area.py" "$RAW" --debugfs-extract "$WORK/vendor-dl/pkg-from-rootfs.fex" 2>"$WORK/vendor-dl/scan.err") \
    || { cat "$WORK/vendor-dl/scan.err" >&2; die "scan of the vendor image failed"; }
eval "$SCAN"
log "vendor boot0: sector $BOOT0_SECTOR, $BOOT0_SIZE bytes, sha256 $BOOT0_SHA256"

# Known SD boot0 builds (table from edk2-a733 release/v0.6.6/install.sh):
case "$BOOT0_SHA256" in
    "$BOOT0_SHA_1_0_6") log "boot0 matches Orange Pi 1.0.6 — the build hardware-tested by edk2-a733" ;;
    "$BOOT0_SHA_1_1_0") log "boot0 matches Orange Pi 1.1.0 (Linux 6.6) — known-good family (untested on hardware by edk2-a733)" ;;
    *) log "note: boot0 is not in edk2-a733's known table; the package rebuild check below is the real integrity gate. sha256 $BOOT0_SHA256" ;;
esac

dd if="$RAW" of="$OUT/boot0.bin" bs=512 skip=$BOOT0_SECTOR count=$(( (BOOT0_SIZE + 511) / 512 )) status=none

# The vendor package to swap EDK2 into: either the raw one found in the
# reserved area, or the one debugfs-extracted from the vendor rootfs.
VENDOR_PKG="$WORK/vendor-dl/package-from-raw.fex"
dd if="$RAW" of="$VENDOR_PKG" bs=512 skip=$PACKAGE_SECTOR \
   count=$(( (PACKAGE_SIZE + 511) / 512 )) status=none
if ! head -c 13 "$VENDOR_PKG" | grep -q sunxi-package; then
    [[ -s $WORK/vendor-dl/pkg-from-rootfs.fex ]] || die "raw package unreadable and no /usr/lib/linux-u-boot-*/boot_package*.fex in the vendor rootfs"
    VENDOR_PKG="$WORK/vendor-dl/pkg-from-rootfs.fex"
    PACKAGE_SECTOR=$DEFAULT_PACKAGE_SECTOR   # where the Orange Pi A733 boot0 family loads the package from
fi
log "vendor boot package: $(du -h "$VENDOR_PKG" | cut -f1) at sector $PACKAGE_SECTOR"

# ---------- 4. rebuild the package with our EDK2 in the u-boot slot ----------
# mkpackage.py (edk2-a733, BSD-2-Clause-Patent): Gate A rebuilds the vendor
# package byte for byte first, then puts EDK2 (stub + FD) in the 'u-boot' slot,
# keeping the vendor BL31 (monitor) and SCP firmware byte-identical, and
# re-parses/checks the result (Gate B). The stub is assembled from stub.S with
# the aarch64 cross assembler, so no binary is taken from anywhere but the FD.
cd "$WORK/src/edk2-a733/tools/spi-release"
log "rebuilding the A733 boot package with EDK2 in the u-boot slot"
python3 mkpackage.py "$VENDOR_PKG" "$OUT/ORANGEPI4PRO_EFI.fd" "$OUT/boot_package.fex" \
    | tee "$OUT/mkpackage.log"

# ---------- 5. record the boot area layout ----------
cat > "$OUT/boot-area.env" <<EOF
BOOT0_SECTOR=$BOOT0_SECTOR
BOOT0_BYTES=$BOOT0_SIZE
PACKAGE_SECTOR=$PACKAGE_SECTOR
PACKAGE_BYTES=$(stat -c %s "$OUT/boot_package.fex")
BOOT0_SHA256=$BOOT0_SHA256
EOF

{
    echo "opi4pro-cleanos vendor blob report"
    echo "vendor image : $(basename "$VENDOR")"
    echo "boot0        : sector $BOOT0_SECTOR ($BOOT0_SIZE bytes, sha256 $BOOT0_SHA256)"
    echo "boot package : sector $PACKAGE_SECTOR ($(stat -c %s "$OUT/boot_package.fex") bytes with EDK2 swapped in)"
    echo "firmware FD  : $(sha256sum "$OUT/ORANGEPI4PRO_EFI.fd" | cut -d' ' -f1)"
} > "$OUT/vendor-report.txt"

log "vendor blobs ready:"
cat "$OUT/boot-area.env"
