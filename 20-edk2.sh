#!/usr/bin/env bash
# 20-edk2.sh — build the EDK2 (TianoCore) UEFI firmware for the Orange Pi 4 Pro
# from the edk2-a733 sources (the first UEFI port for the Allwinner A733).
#
# edk2-a733 is an overlay, not a standalone tree: it supplies Platform/OrangePi
# and Silicon/Allwinner and must be linked into a full EDK2 workspace. This
# script follows the project's documented setup exactly (README "Setting up
# from a fresh clone", verified end-to-end upstream on a clean Ubuntu):
#   1. upstream EDK2 @b03a21a63e + submodules
#   2. BaseTools compiled
#   3. the overlay symlinked in (Platform/OrangePi, Silicon/Allwinner, build_edk2.sh)
#   4. the overlay's patches/ applied onto EDK2 (the entry-point debug prologue
#      patch is what build_edk2.sh's post-build entry-patch step searches for)
#   5. bash build_edk2.sh — platform Platform/OrangePi/OrangePi4ProPkg/OrangePi4Pro.dsc,
#      GCC AARCH64, DEBUG build (the hardware-tested configuration, logs on UART0)
#
# NOTE: build_edk2.sh sources edksetup.sh, which defeats `set -e`: it returns 0
# even when the build fails. We therefore verify the artifacts explicitly.
# Output in $OUT: ORANGEPI4PRO_EFI.fd
# SPDX-License-Identifier: MIT
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=common.sh
source "$HERE/common.sh"

clone_pinned "$EDK2_A733_REPO" "$EDK2_A733_COMMIT" "$WORK/src/edk2-a733"

# 1. upstream EDK2 workspace at the pinned commit (with submodules)
EDK2="$WORK/src/edk2"
if [[ ! -d $EDK2/.git ]]; then
    log "cloning upstream EDK2 @ ${EDK2_UPSTREAM_COMMIT} (blob-filtered clone)"
    git clone --filter=blob:none "$EDK2_UPSTREAM_REPO" "$EDK2"
    git -C "$EDK2" checkout "$EDK2_UPSTREAM_COMMIT"
fi
log "initializing EDK2 submodules"
git -C "$EDK2" submodule update --init --recursive --depth 1

# 2. BaseTools (edksetup.sh does NOT build them; the build fails without this)
if [[ ! -f $EDK2/BaseTools/Source/C/bin/build ]]; then
    log "compiling EDK2 BaseTools"
    make -C "$EDK2/BaseTools" -j"$(nproc)"
fi

# 3. link the overlay into the workspace (same three links the project uses)
mkdir -p "$EDK2/Platform" "$EDK2/Silicon"
ln -sfn "$WORK/src/edk2-a733/Platform/OrangePi" "$EDK2/Platform/OrangePi"
ln -sfn "$WORK/src/edk2-a733/Silicon/Allwinner" "$EDK2/Silicon/Allwinner"
ln -sfn "$WORK/src/edk2-a733/build_edk2.sh" "$EDK2/build_edk2.sh"

# 4. apply the overlay's EDK2 patches (mandatory)
log "applying edk2-a733 patches onto EDK2"
cd "$EDK2"
if ! git diff --quiet 2>/dev/null || ! git diff --cached --quiet 2>/dev/null; then
    log "patches already applied (dirty tree) — skipping"
else
    for p in "$WORK/src/edk2-a733/patches/"*.patch; do
        git apply "$p"
    done
fi

# 5. build
log "building EDK2 UEFI firmware for the Orange Pi 4 Pro"
bash build_edk2.sh

# build_edk2.sh exits 0 even on failure — verify the real artifacts:
FD="$EDK2/Build/OrangePi4Pro/DEBUG_GCC/FV/ORANGEPI4PRO_EFI.fd"
UIMG="$EDK2/Build/OrangePi4Pro/DEBUG_GCC/FV/ORANGEPI4PRO_EFI_arm32.uimg"
[[ -s $FD ]]   || die "ORANGEPI4PRO_EFI.fd was not produced — the EDK2 build failed (see the log above)"
[[ -s $UIMG ]] || die "ORANGEPI4PRO_EFI_arm32.uimg was not produced — the entry-point patch step failed (are the patches/ applied?)"

install -m 644 "$FD" "$OUT/ORANGEPI4PRO_EFI.fd"

log "EDK2 firmware done:"
ls -la "$OUT/ORANGEPI4PRO_EFI.fd"
sha256sum "$OUT/ORANGEPI4PRO_EFI.fd"
