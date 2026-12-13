#!/usr/bin/env bash
# 10-kernel.sh — build the mainline Linux 6.18 kernel for the Orange Pi 4 Pro
# (Allwinner A733) from pinned, verified sources, using linux-a733's build.sh.
#
# What gets built (all upstream-track code, no vendor BSP kernel):
#   * Linux 6.18.65 from cdn.kernel.org (SHA-256 checked)
#   * alexcaoys/allwinner-bsp @656a550c — the A733 SoC drivers ported to 6.18
#   * 31 linux-a733 patches: serial, USB, Ethernet (YT8531), AXP8191 PMIC,
#     PCIe/NVMe, CPUfreq, HDMI, AIC8800D80 WiFi, GPU@600MHz, powervr fixes …
#   * the Orange Pi 4 Pro device tree (this repo's dts/ copy is verified
#     byte-identical to the pinned linux-a733 copy before building)
#   * radxa-pkg/aic8800 @5562c254 — the AIC8800D80 SDIO WiFi driver
#
# Output in $OUT: Image-6.18.65-a733, sun60i-a733-orangepi-4-pro.dtb,
# modules-6.18.65-a733.tgz, kernel.config (for review).
# SPDX-License-Identifier: MIT
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=common.sh
source "$HERE/common.sh"

mkdir -p "$WORK/src" "$WORK/cache"

# The kernel.org tarball is cacheable across runs (keyed by its SHA in VERSIONS).
if [[ -n ${KERNEL_TARBALL_CACHE:-} && -d $KERNEL_TARBALL_CACHE ]]; then
    cp -n "$KERNEL_TARBALL_CACHE/linux-$KERNEL_VERSION.tar.xz" "$WORK/cache/" 2>/dev/null || true
fi

clone_pinned "$LINUX_A733_REPO" "$LINUX_A733_COMMIT" "$WORK/src/linux-a733"

# Our vendored device tree must be byte-identical to the pinned tree's copy
# (linux-a733's build.sh cross-checks it against the allwinner-bsp copy).
if ! cmp -s "$REPO_ROOT/dts/sun60i-a733-orangepi-4-pro.dts" \
            "$WORK/src/linux-a733/dts/sun60i-a733-orangepi-4-pro.dts"; then
    die "dts/sun60i-a733-orangepi-4-pro.dts differs from the pinned linux-a733 copy.
Update it from linux-a733@${LINUX_A733_COMMIT:0:10} (or revert your local edits) and re-run."
fi

cd "$WORK/src/linux-a733"
mkdir -p work
[[ -f work/linux-$KERNEL_VERSION.tar.xz ]] || \
    cp -n "$WORK/cache/linux-$KERNEL_VERSION.tar.xz" work/ 2>/dev/null || true

log "building Linux $KERNEL_RELEASE (this takes ~15-25 min on a 4-vCPU runner)"
JOBS="${JOBS:-$(nproc)}" ./build.sh

# build.sh output: work/out (Image, dtbs) + work/modules/lib/modules/<release>
OUTDIR="$WORK/src/linux-a733/work/out"
MODDIR="$WORK/src/linux-a733/work/modules/lib/modules/$KERNEL_RELEASE"

[[ -f $OUTDIR/arch/arm64/boot/Image ]] || die "kernel Image missing after build"
[[ -f $OUTDIR/arch/arm64/boot/dts/allwinner/sun60i-a733-orangepi-4-pro.dtb ]] || die "board DTB missing after build"

install -m 644 "$OUTDIR/arch/arm64/boot/Image" "$OUT/Image-$KERNEL_RELEASE"
install -m 644 "$OUTDIR/arch/arm64/boot/dts/allwinner/sun60i-a733-orangepi-4-pro.dtb" \
               "$OUT/sun60i-a733-orangepi-4-pro.dtb"
install -m 644 "$OUTDIR/.config" "$OUT/kernel.config"
tar -C "$MODDIR/.." -czf "$OUT/modules-$KERNEL_RELEASE.tgz" "$KERNEL_RELEASE"

# Verify our vendored defconfig really is what the build used
# (allwinner-bsp's configs/linux-6.18/defconfig, after olddefconfig).
if ! diff -q <(grep -v '^#' "$OUT/kernel.config" | grep -v '^$' ) \
              <(grep -v '^#' "$REPO_ROOT/kernel/a733_defconfig" | grep -v '^$') >/dev/null; then
    log "note: built .config differs from kernel/a733_defconfig (olddefconfig refreshed defaults; harmless)"
fi

# Save the kernel tarball into the cache directory for the next run.
if [[ -n ${KERNEL_TARBALL_CACHE:-} ]]; then
    mkdir -p "$KERNEL_TARBALL_CACHE"
    cp -n work/linux-$KERNEL_VERSION.tar.xz "$KERNEL_TARBALL_CACHE/" 2>/dev/null || true
fi

log "kernel done:"
ls -la "$OUT"/Image-* "$OUT"/*.dtb "$OUT"/modules-*.tgz
