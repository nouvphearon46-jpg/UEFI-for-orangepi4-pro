#!/usr/bin/env bash
# common.sh — shared helpers for the opi4pro-cleanos build scripts.
# Sourced by every scripts/NN-*.sh; never run directly.
# SPDX-License-Identifier: MIT

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[1]}")/.." && pwd)"
# shellcheck source=../VERSIONS
source "$REPO_ROOT/VERSIONS"

WORK="${WORK:-$REPO_ROOT/.work}"
OUT="$WORK/out"
mkdir -p "$OUT"

log()  { printf '\e[1;34m[opi4pro]\e[0m %s\n' "$*"; }
die()  { printf '\e[1;31m[opi4pro] FATAL:\e[0m %s\n' "$*" >&2; exit 1; }

# fetch_pinned <url> <sha256> <output-file>
fetch_pinned() {
    local url=$1 sha=$2 out=$3
    if [[ -f $out ]]; then
        echo "$sha  $out" | sha256sum -c --quiet && { log "using cached $(basename "$out")"; return 0; }
        rm -f "$out"
    fi
    log "downloading $(basename "$out")"
    curl -fL --retry 3 --retry-delay 5 -o "$out" "$url" || die "download failed: $url"
    echo "$sha  $out" | sha256sum -c --quiet || die "SHA-256 mismatch for $out (wanted $sha)"
}

# clone_pinned <url> <commit> <target-dir>
clone_pinned() {
    local url=$1 commit=$2 dir=$3
    if [[ -d $dir/.git ]]; then
        [[ $(git -C "$dir" rev-parse HEAD) == "$commit" ]] && { log "using cached clone $(basename "$dir") @$commit"; return 0; }
        rm -rf "$dir"
    fi
    log "cloning $(basename "$dir") @ ${commit:0:10}"
    git init -q "$dir"
    git -C "$dir" remote add origin "$url"
    git -C "$dir" fetch -q --depth 1 origin "$commit"
    git -C "$dir" checkout -q FETCH_HEAD
}

require_qemu_binfmt() {
    # The arm64 chroot/debootstrap needs a qemu-aarch64 handler registered with the
    # F (fix binary) flag, exactly as edk2-a733's build-ubuntu-image.sh checks for.
    if ! grep -qs '^flags:.*F' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null; then
        die "qemu-aarch64 binfmt handler with the F flag is not registered. Run first:
  docker run --rm --privileged multiarch/qemu-user-static --reset -p yes --persistent yes"
    fi
}
