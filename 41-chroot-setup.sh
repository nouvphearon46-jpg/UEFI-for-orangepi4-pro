#!/usr/bin/env bash
# 41-chroot-setup.sh — runs INSIDE the arm64 rootfs chroot (as root, under
# qemu-aarch64): installs the system, kernel modules, GPU firmware, Mesa
# 26.3.1 (PowerVR Vulkan driver + Zink) and the edk2-a733 board support.
# Invoked by 40-rootfs.sh; do not run by hand.
# SPDX-License-Identifier: MIT
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

source /tmp/setup/env          # FLAVOR, WIFI_FW_PREINSTALL, MESA_JOBS, KREL, DISK_ID, ROOT_UUID, ESP_ID, ...
S=/tmp/setup
F=$S/rootfs-files             # edk2-a733 board-support files (BSD-2-Clause-Patent)

echo "== 1. apt sources"
cat > /etc/apt/sources.list <<EOF
deb http://ports.ubuntu.com/ubuntu-ports $UBUNTU_SUITE main restricted universe multiverse
deb http://ports.ubuntu.com/ubuntu-ports $UBUNTU_SUITE-updates main restricted universe multiverse
deb-src http://ports.ubuntu.com/ubuntu-ports $UBUNTU_SUITE main restricted universe multiverse
EOF
apt-get update

echo "== 2. base system"
apt-get install -y --no-install-recommends \
    systemd-sysv udev kmod sudo locales tzdata ca-certificates \
    network-manager openssh-server bluez rfkill chrony \
    e2fsprogs dosfstools cloud-guest-utils gdisk grub-efi-arm64-bin \
    mesa-utils vulkan-tools curl wget patch xz-utils nano less \
    systemd-zram-generator python3

if [ "$FLAVOR" = xfce ]; then
    echo "== 2b. XFCE desktop (light, GPU-composited through Zink)"
    apt-get install -y xubuntu-desktop-minimal lightdm blueman
    echo /usr/sbin/lightdm > /etc/X11/default-display-manager
    ln -sf /lib/systemd/system/lightdm.service /etc/systemd/system/display-manager.service
    systemctl set-default graphical.target
fi

echo "== 3. kernel $KREL (modules from the mainline 6.18 linux-a733 build)"
mkdir -p /usr/lib/modules
rm -rf /usr/lib/modules/$KREL
tar -C /usr/lib/modules -xzf $S/modules.tgz
rm -f /usr/lib/modules/$KREL/build /usr/lib/modules/$KREL/source
depmod -a $KREL

echo "== 4. PowerVR BXM-4-64 GPU firmware ($GPU_FW_NAME, from linux-firmware)"
# Only the one file the DTB names is installed (the distro linux-firmware is
# hundreds of MB of unrelated blobs): download the package, extract, verify,
# install, drop the package again.
mkdir -p /var/tmp/lfw && cd /var/tmp/lfw
apt-get download linux-firmware >/dev/null
dpkg-deb -x linux-firmware_*_arm64.deb extracted/
FW=extracted/lib/firmware/powervr/$GPU_FW_NAME
[ -f "$FW" ] || { echo "Ubuntu's linux-firmware has no powervr/$GPU_FW_NAME" >&2; exit 1; }
echo "$GPU_FW_SHA  $FW" | sha256sum -c --quiet || {
    echo "GPU firmware SHA-256 mismatch:" >&2
    echo "  got:      $(sha256sum "$FW" | cut -d' ' -f1)" >&2
    echo "  expected: $GPU_FW_SHA" >&2; exit 1; }
install -D -m 644 "$FW" /usr/lib/firmware/powervr/$GPU_FW_NAME
for lic in extracted/lib/firmware/powervr/LICENSE* extracted/usr/share/doc/linux-firmware/copyright; do
    [ -f "$lic" ] && install -D -m 644 "$lic" /usr/share/doc/a733-powervr-firmware/$(basename "$lic") || true
done
cd / && rm -rf /var/tmp/lfw

echo "== 5. Mesa $MESA_VERSION with the PowerVR Vulkan driver + Zink (source build)"
# linux-a733's build-mesa.sh: OpenGL/GLES/EGL/GBM through Zink on the PowerVR
# Vulkan driver for every program with no environment variables. Installs to
# /usr/local, next to (and ahead of) Ubuntu's Mesa.
apt-get install -y --no-install-recommends meson ninja-build glslang-tools
apt-get build-dep -y mesa
WORKDIR=/var/tmp/mesa-build JOBS=$MESA_JOBS sh $S/mesa/build-mesa.sh | tail -3

echo "== 6. board support (edk2-a733 files: tested on the Orange Pi 4 Pro)"
mkdir -p /usr/local/sbin /etc/systemd/system-generators
install -m 755 $F/a733-firstboot     /usr/local/sbin/
install -m 755 $F/a733-board-init    /usr/local/sbin/
install -m 755 $F/a733-bt-addr       /usr/local/sbin/
install -m 755 $F/a733-bt-reset      /usr/local/sbin/
install -m 755 $F/a733-wifi-firmware /usr/local/sbin/
install -m 755 $F/a733-esp-generator /etc/systemd/system-generators/a733-esp-generator
# firstboot templates: image-wide IDs, replaced with random ones on first boot
ESP_UUID="${ESP_ID:0:4}-${ESP_ID:4:4}"
sed -i -e "s/@DISK_ID@/$DISK_ID/" -e "s/@ROOT_UUID@/$ROOT_UUID/" -e "s/@ESP_UUID@/$ESP_UUID/" \
    /usr/local/sbin/a733-firstboot
grep -q '@' /usr/local/sbin/a733-firstboot && { echo "unfilled placeholder in a733-firstboot" >&2; exit 1; }
mkdir -p /etc/NetworkManager/dispatcher.d
install -m 755 $F/90-a733-wifi-firmware   /etc/NetworkManager/dispatcher.d/
[ -f $F/a733-ethernet-leds ] && install -m 755 $F/a733-ethernet-leds /usr/local/sbin/ || true
[ -f $F/90-a733-ethernet-leds ] && install -m 755 $F/90-a733-ethernet-leds /etc/NetworkManager/dispatcher.d/ || true
cp $F/*.service /etc/systemd/system/
install -m 644 $F/61-a733-gpu-name.rules /etc/udev/rules.d/
install -m 644 $F/70-a733-no-acl.rules    /etc/udev/rules.d/ 2>/dev/null || true
mkdir -p /etc/systemd/system.conf.d /etc/X11/xorg.conf.d
install -m 644 $F/60-a733-watchdog.conf /etc/systemd/system.conf.d/ 2>/dev/null || true
install -m 644 $F/20-a733-display.conf  /etc/X11/xorg.conf.d/ 2>/dev/null || true
printf 'aic8800_fdrv\n' > /etc/modules-load.d/aic8800.conf
systemctl enable a733-board-init.service a733-bluetooth.service \
                a733-firstboot.service a733-wifi-firmware.service

echo "== 7. system config"
cat > /etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = min(ram / 2, 4096)
compression-algorithm = lzo-rle
swap-priority = 100
EOF
cat > /etc/apt/preferences.d/no-generic-kernel <<'EOF'
# This image boots the linux-a733 mainline 6.18 kernel on its ESP; Ubuntu's
# generic kernels have no A733 (sun60iw2) support and must not be installed.
Package: linux-image-* linux-modules-* linux-generic* linux-headers-* linux-image linux-virtual* flash-kernel
Pin: release *
Pin-Priority: -1
EOF
printf 'network:\n  version: 2\n  renderer: NetworkManager\n' > /etc/netplan/01-network-manager-all.yaml
chmod 600 /etc/netplan/01-network-manager-all.yaml
cat > /etc/fstab <<EOF
/dev/root  /  ext4  errors=remount-ro  0 1
EOF
mkdir -p /boot/efi
echo a733 > /etc/hostname           # a733-firstboot renames it after the board
printf '127.0.0.1 localhost\n127.0.1.1 a733\n' > /etc/hosts
locale-gen en_US.UTF-8; update-locale LANG=en_US.UTF-8
useradd -m -s /bin/bash -G sudo,adm,audio,video,render,input,plugdev,netdev,bluetooth ubuntu || true
echo 'ubuntu:ubuntu' | chpasswd; chage -d 0 ubuntu     # must change at first login

if [ "$WIFI_FW_PREINSTALL" = 1 ]; then
    echo "== 8. AIC8800D80 WiFi/BT firmware preinstall (from Orange Pi's public repo, SHA-pinned)"
    /usr/local/sbin/a733-wifi-firmware || echo "wifi firmware preinstall failed (will retry on first boot)"
else
    echo "== 8. AIC8800D80 firmware: fetched on first boot by a733-wifi-firmware (default)"
fi

echo "== 9. cleanup"
rm -f /etc/ssh/ssh_host_*; : > /etc/machine-id; rm -f /var/lib/dbus/machine-id
apt-get clean; rm -rf /var/lib/apt/lists/* /var/tmp/mesa-build
ldconfig
echo "chroot setup complete."
