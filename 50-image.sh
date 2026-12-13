#!/usr/bin/env bash
# 50-image.sh — assemble opi4pro-clean.img: one MBR SD card image holding the
# complete boot chain (boot0 at 8 KiB, the EDK2 boot package, GRUB on the ESP,
# kernel + DTB) plus the Ubuntu 26.04 rootfs; then compress and checksum it.
#
# Layout (all conventions of the edk2-a733 project, verified on hardware):
#   sector 0       MBR, label-id 0xa733b001, p1 = ESP FAT32 (512 MB, type 0xEF),
#                  p2 = ext4 root — both starting at sector 65536 (32 MiB)
#   sector 16      boot0 (8 KiB offset, where the Allwinner boot ROM reads)
#   sector S        boot package (toc1): EDK2 in the u-boot slot, vendor BL31 + SCP
#   sectors 64000-65039  reserved 520 KiB UEFI variable store area (left blank)
#   p1 \EFI\BOOT\BOOTAA64.EFI (GRUB) + grub.cfg, \vmlinuz-6.18.65-a733, \dtb\*.dtb
# SPDX-License-Identifier: MIT
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=common.sh
source "$HERE/common.sh"

R="$WORK/rootfs"
for f in boot0.bin boot_package.fex boot-area.env Image-$KERNEL_RELEASE sun60i-a733-orangepi-4-pro.dtb; do
    [[ -f $OUT/$f ]] || die "missing $OUT/$f (run the earlier build steps)"
done
# shellcheck source=../out/boot-area.env
eval "$(cat "$OUT/boot-area.env")"      # BOOT0_SECTOR, PACKAGE_SECTOR, ...

echo "== 1. sizing"
ROOT_MB=$(( $(sudo du -sm "$R" | cut -f1) * 13 / 10 + 512 ))
TOTAL_MB=$(( ESP_START_SECTOR / 2048 + ESP_MB + ROOT_MB ))
log "rootfs $(sudo du -sh "$R" | cut -f1) -> image of ${TOTAL_MB} MB (root grows to fill the card on first boot)"

IMG="$OUT/$IMAGE_NAME"
rm -f "$IMG"
truncate -s "${TOTAL_MB}M" "$IMG"

echo "== 2. partition table (MBR; sectors 1-65535 reserved for the boot chain)"
sfdisk -q "$IMG" <<EOF
label: dos
label-id: 0x$DISK_ID
start=$ESP_START_SECTOR, size=$(( ESP_MB * 2048 )), type=ef
start=$(( ESP_START_SECTOR + ESP_MB * 2048 )), type=83
EOF

echo "== 3. filesystems"
LOOP=$(sudo losetup -Pf --show "$IMG")
trap 'sudo umount -R "$LOOP"p1 "$LOOP"p2 2>/dev/null || true; sudo losetup -d "$LOOP" 2>/dev/null || true' EXIT
sudo mkfs.vfat  -F32 -n "$ESP_LABEL" -i "$ESP_ID" "${LOOP}p1" >/dev/null
sudo mkfs.ext4 -q -L opi4pro-root -U "$ROOT_UUID" -O metadata_csum_seed "${LOOP}p2"

M="$WORK/mnt"
sudo rm -rf "$M"; mkdir -p "$M"
sudo mount "${LOOP}p2" "$M"
sudo mkdir -p "$M/boot/efi"
sudo mount "${LOOP}p1" "$M/boot/efi"

echo "== 4. rootfs -> image"
sudo cp -a "$R"/. "$M"/

echo "== 5. ESP: kernel, DTB, GRUB"
E="$M/boot/efi"
sudo install -m 644 "$OUT/Image-$KERNEL_RELEASE" "$E/vmlinuz-$KERNEL_RELEASE"
sudo mkdir -p "$E/dtb" "$E/EFI/BOOT"
sudo install -m 644 "$OUT/sun60i-a733-orangepi-4-pro.dtb" "$E/dtb/sun60i-a733-orangepi-4-pro.dtb"
# GRUB (arm64-efi, no device in its prefix: it reads \EFI\BOOT\grub.cfg from the
# volume it was loaded from), exactly as the edk2-a733 images build it.
sudo chroot "$M" grub-mkimage -O arm64-efi -p /EFI/BOOT -o /boot/efi/EFI/BOOT/BOOTAA64.EFI \
    part_msdos part_gpt fat ext2 normal linux fdt configfile echo test regexp probe sleep ls cat \
    efi_gop gfxterm font all_video
sed -e "s/@ROOT_PARTUUID@/$DISK_ID-02/" -e "s/@EXTRA_ARGS@/quiet/" \
    "$HERE/chroot/grub.cfg" > "$OUT/grub.cfg.final"
grep -q '@' "$OUT/grub.cfg.final" && die "unfilled placeholder in grub.cfg"
sudo install -m 644 "$OUT/grub.cfg.final" "$E/EFI/BOOT/grub.cfg"

sudo sync
sudo umount "$M/boot/efi" "$M"
sudo losetup -d "$LOOP"; trap - EXIT

echo "== 6. boot chain into the reserved area"
# boot0 at 8 KiB (sector 16) and the boot package at the sector the vendor image
# used — the sector its boot0 loads the package from.
sudo dd if="$OUT/boot0.bin"     of="$IMG" bs=512 seek=$BOOT0_SECTOR conv=notrunc status=none
sudo dd if="$OUT/boot_package.fex" of="$IMG" bs=512 seek=$PACKAGE_SECTOR conv=notrunc status=none

echo "== 7. verify"
python3 - "$IMG" "$BOOT0_SECTOR" "$PACKAGE_SECTOR" "$ESP_START_SECTOR" <<'EOF'
import struct, sys
img, boot0_sector, pkg_sector, first_part = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
d = open(img, 'rb')
def at(sec, n):
    d.seek(sec * 512); return d.read(n)
mbr = at(0, 512)
assert mbr[510:512] == b'\x55\xaa', 'MBR signature'
assert at(boot0_sector, 12)[4:12] == b'eGON.BT0', 'no eGON.BT0 at the boot0 sector'
assert at(pkg_sector, 13) == b'sunxi-package', 'no sunxi-package at the package sector'
starts = [struct.unpack_from('<I', mbr, 446 + 16 * i + 8)[0] for i in range(4) if mbr[446 + 16 * i + 4] != 0]
assert min(starts) >= first_part, 'a partition starts inside the reserved boot area'
# the UEFI variable store (sectors 64000-65039) must be blank on a fresh card
d.seek(64000 * 512); store = d.read(520 * 1024)
assert store.strip(b'\x00\xff') == b'', 'UEFI variable store area is not blank'
print('image check: MBR OK, boot0 @ %d, package @ %d, partitions >= %d, variable store blank'
      % (boot0_sector, pkg_sector, first_part))
EOF

echo "== 8. compress + checksums"
sha256sum "$IMG" > "$OUT/SHA256SUMS"
xz -T0 -6 -k -f "$IMG"
(cd "$OUT" && sha256sum "$IMAGE_NAME.xz" >> SHA256SUMS)

cat > "$OUT/build-report.txt" <<EOF
opi4pro-cleanos build report
============================
kernel       : Linux $KERNEL_RELEASE (mainline 6.18 + linux-a733 A733 patches, powervr DRM for BXM-4-64)
kernel config: kernel.config in the artifacts (same content as kernel/a733_defconfig of the repo)
UEFI         : ORANGEPI4PRO_EFI.fd from edk2-a733 @${EDK2_A733_COMMIT:0:10} (DEBUG build, UART0 115200)
boot chain   : boot0 @ sector $BOOT0_SECTOR (8 KiB), boot package @ sector $PACKAGE_SECTOR
rootfs       : Ubuntu $UBUNTU_SUITE ($FLAVOR), Mesa $MESA_VERSION with PowerVR Vulkan + Zink
image        : $IMAGE_NAME (MBR disk-id 0x$DISK_ID, ESP $ESP_MB MB, root ext4 UUID $ROOT_UUID)
first boot   : root grows to fill the card, IDs randomized, SSH host keys created,
               AIC8800 WiFi/BT firmware fetched from Orange Pi's public repo,
               hostname becomes 'orangepi4pro'. Login: ubuntu / ubuntu (must change).
EOF
cat "$OUT/vendor-report.txt" >> "$OUT/build-report.txt"

log "image ready:"
ls -la "$OUT/$IMAGE_NAME.xz"
cat "$OUT/SHA256SUMS"
