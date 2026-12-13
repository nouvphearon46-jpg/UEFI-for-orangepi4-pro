#!/usr/bin/env bash
# 40-rootfs.sh — build the clean Ubuntu 26.04 LTS (Resolute Raccoon) arm64
# rootfs for the Orange Pi 4 Pro with debootstrap under qemu-user-static.
#
# Then chroot into it (scripts/chroot/41-chroot-setup.sh) to install the
# kernel modules, the PowerVR GPU firmware, Mesa 26.3.1 with the PowerVR
# Vulkan driver + Zink, and the A733 board support files from edk2-a733.
# Output: $WORK/rootfs (a full rootfs directory).
# SPDX-License-Identifier: MIT
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=common.sh
source "$HERE/common.sh"

require_qemu_binfmt
R="$WORK/rootfs"

# debootstrap on the runner may not know Ubuntu 26.04's suite name yet: all
# modern Ubuntu suites use the "gutsy" script, so create the symlink if absent.
SUITES=/usr/share/debootstrap/scripts
if [[ ! -f $SUITES/$UBUNTU_SUITE && -f $SUITES/gutsy ]]; then
    sudo ln -sf gutsy "$SUITES/$UBUNTU_SUITE"
    log "linked debootstrap suite '$UBUNTU_SUITE' -> gutsy"
fi

if [[ -d $R/usr && -x $R/usr/bin/apt-get && ${RESUME:-0} = 1 ]]; then
    log "RESUME=1: reusing $R"
else
    rm -rf "$R"; mkdir -p "$R"
    log "debootstrap --foreign $UBUNTU_SUITE arm64 (stage 1, downloads packages)"
    sudo debootstrap --foreign --arch=arm64 --variant=minbase \
        --components=main,restricted,universe,multiverse \
        "$UBUNTU_SUITE" "$R" "$UBUNTU_MIRROR" \
        || die "debootstrap stage 1 failed (if this is a keyring/signature problem with a new
suite, retry once; Ubuntu's archive signing key is long-lived)"
    sudo install -m 755 "$(command -v qemu-aarch64-static)" "$R/usr/bin/qemu-aarch64-static"

    log "debootstrap second stage (arm64 binaries under qemu)"
    sudo chroot "$R" /debootstrap/debootstrap --second-stage < /dev/null \
        > "$WORK/debootstrap-stage2.log" 2>&1 \
        || { tail -30 "$WORK/debootstrap-stage2.log" >&2; die "debootstrap second stage failed"; }
    tail -3 "$WORK/debootstrap-stage2.log"
fi

# ---- run the chroot setup (apt, kernel modules, firmware, Mesa, services) ----
sudo install -m 644 /etc/resolv.conf "$R/etc/resolv.conf"
sudo mkdir -p "$R/tmp/setup"
sudo cp "$HERE/chroot/41-chroot-setup.sh" "$R/tmp/setup/"
sudo cp "$HERE/chroot/grub.cfg"            "$R/tmp/setup/"

# inputs the chroot script needs
sudo cp "$OUT/Image-$KERNEL_RELEASE"          "$R/tmp/setup/vmlinuz"
sudo cp "$OUT/sun60i-a733-orangepi-4-pro.dtb"  "$R/tmp/setup/board.dtb"
sudo cp "$OUT/modules-$KERNEL_RELEASE.tgz"     "$R/tmp/setup/modules.tgz"

# linux-a733's Mesa build (script + patches) runs inside the chroot
sudo cp -r "$WORK/src/linux-a733/mesa"         "$R/tmp/setup/mesa"
# edk2-a733's board-support files (firstboot, esp-generator, wifi firmware
# fetcher, bluetooth, udev rules — all BSD-2-Clause-Patent)
sudo cp -r "$WORK/src/edk2-a733/scripts/image/rootfs" "$R/tmp/setup/rootfs-files"

cat > "$WORK/chroot.env" <<EOF
FLAVOR=$FLAVOR
WIFI_FW_PREINSTALL=$WIFI_FW_PREINSTALL
MESA_JOBS=$MESA_JOBS
KERNEL_RELEASE=$KERNEL_RELEASE
KREL=$KERNEL_RELEASE
UBUNTU_SUITE=$UBUNTU_SUITE
MESA_VERSION=$MESA_VERSION
DISK_ID=$DISK_ID
ROOT_UUID=$ROOT_UUID
ESP_ID=$ESP_ID
GPU_FW_NAME=$GPU_FW_NAME
GPU_FW_SHA=$GPU_FW_SHA
WIFI_FW_BASE=$WIFI_FW_BASE
HCIATTACH_URL=$HCIATTACH_URL
HCIATTACH_SHA=$HCIATTACH_SHA
EOF
sudo cp "$WORK/chroot.env" "$R/tmp/setup/env"

log "chroot setup (apt install of ~hundreds of packages + Mesa source build; longest step)"
for d in dev dev/pts proc sys run; do
    sudo mount --bind /$d "$R/$d" && sudo mount --make-slave "$R/$d"
done
trap 'sudo umount -R "$R/dev" "$R/proc" "$R/sys" "$R/run" 2>/dev/null || true' EXIT
sudo chroot "$R" /bin/bash /tmp/setup/41-chroot-setup.sh
sudo umount -R "$R/dev" "$R/proc" "$R/sys" "$R/run" || true
trap - EXIT

sudo rm -rf "$R/tmp/setup" "$R/usr/bin/qemu-aarch64-static"
sudo rm -f "$R/etc/resolv.conf"; sudo cp /etc/resolv.conf "$R/etc/resolv.conf" 2>/dev/null || true

log "rootfs ready: $(sudo du -sh "$R" | cut -f1)"
