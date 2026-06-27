#!/usr/bin/env bash
# scripts/bundle.sh — deterministic release tarball assembly script
#
# Usage:
#   bash scripts/bundle.sh <version> <release-dir>
#
# Arguments:
#   $1  version string (e.g. v0.1.0)
#   $2  release build directory (e.g. .build/arm64-apple-macosx/release)
#
# Prerequisites (guaranteed by the caller):
#   - $2/kanata (signed)
#   - .artifacts/kernel/vmlinux
#   - .artifacts/nat-kernel/vmlinux
#   - .artifacts/gw-image/ (OCI layout directory)
#   - .build/kanata-probe/kanata-probe
#   - signing/vm.entitlements
#
# Output:
#   kanata-<version>-arm64-macos.tar.gz (in the current directory)
#
# Layout per ADR-0015 §Decision-1:
#   kanata-<version>/
#   ├── bin/
#   │   ├── kanata
#   │   └── kanata_ControlPlane.bundle/  (SwiftPM resource bundle)
#   ├── kernel/
#   │   └── vmlinux
#   ├── nat-kernel/
#   │   └── vmlinux
#   ├── gw-image/        (OCI layout)
#   ├── probe/
#   │   └── kanata-probe
#   ├── share/kanata/
#   │   └── vm.entitlements
#   └── VERSION

set -euo pipefail

# ---------------------------------------------------------------------------
# Argument validation
# ---------------------------------------------------------------------------
if [ $# -ne 2 ]; then
    echo "ERROR: wrong number of arguments." >&2
    echo "Usage: $0 <version> <release-dir>" >&2
    exit 1
fi

VERSION="$1"
RELEASE_DIR="$2"

# Basic version format check (must start with 'v')
case "$VERSION" in
    v*) ;;
    *)
        echo "ERROR: version must start with 'v' (e.g. v0.1.0). got: $VERSION" >&2
        exit 1
        ;;
esac

# ---------------------------------------------------------------------------
# Path definitions
# ---------------------------------------------------------------------------
ARTIFACTS_DIR=".artifacts"
KERNEL_DEST="${ARTIFACTS_DIR}/kernel/vmlinux"
NAT_KERNEL_DEST="${ARTIFACTS_DIR}/nat-kernel/vmlinux"
GW_IMAGE_DIR="${ARTIFACTS_DIR}/gw-image"
KANATA_PROBE_DEST=".build/kanata-probe/kanata-probe"
ENTITLEMENTS="signing/vm.entitlements"

BUNDLE_NAME="kanata-${VERSION}-arm64-macos"
TARBALL="${BUNDLE_NAME}.tar.gz"

# ---------------------------------------------------------------------------
# Verify prerequisite files exist
# ---------------------------------------------------------------------------
check_file() {
    if [ ! -f "$1" ]; then
        echo "ERROR: file not found: $1" >&2
        exit 1
    fi
}

check_dir() {
    if [ ! -d "$1" ]; then
        echo "ERROR: directory not found: $1" >&2
        exit 1
    fi
}

check_file "${RELEASE_DIR}/kanata"
check_dir  "${RELEASE_DIR}/kanata_ControlPlane.bundle"
check_file "${KERNEL_DEST}"
check_file "${NAT_KERNEL_DEST}"
check_dir  "${GW_IMAGE_DIR}"
check_file "${KANATA_PROBE_DEST}"
check_file "${ENTITLEMENTS}"

echo "==> bundle.sh: assembling ${TARBALL} (version=${VERSION})"

# ---------------------------------------------------------------------------
# Working directory: reserve a deterministic temporary area with mktemp
# ---------------------------------------------------------------------------
WORK_DIR="$(mktemp -d)"
# Always clean up on script exit
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

STAGE="${WORK_DIR}/${BUNDLE_NAME}"

# ---------------------------------------------------------------------------
# Create directory structure
# ---------------------------------------------------------------------------
mkdir -p \
    "${STAGE}/bin" \
    "${STAGE}/kernel" \
    "${STAGE}/nat-kernel" \
    "${STAGE}/gw-image" \
    "${STAGE}/probe" \
    "${STAGE}/share/kanata"

# ---------------------------------------------------------------------------
# Copy files
# ---------------------------------------------------------------------------

# Binary (pre-signed)
cp "${RELEASE_DIR}/kanata" "${STAGE}/bin/kanata"

# Ensure execute bit is set
chmod 755 "${STAGE}/bin/kanata"

# SwiftPM resource bundle (must sit next to the binary for Bundle.module to find it)
cp -R "${RELEASE_DIR}/kanata_ControlPlane.bundle" "${STAGE}/bin/kanata_ControlPlane.bundle"

# Standard kernel
cp "${KERNEL_DEST}" "${STAGE}/kernel/vmlinux"

# NAT kernel
cp "${NAT_KERNEL_DEST}" "${STAGE}/nat-kernel/vmlinux"

# Gateway OCI image (recursive directory copy)
cp -R "${GW_IMAGE_DIR}/." "${STAGE}/gw-image/"

# kanata-probe (static ARM64 Linux binary)
cp "${KANATA_PROBE_DEST}" "${STAGE}/probe/kanata-probe"
chmod 755 "${STAGE}/probe/kanata-probe"

# Entitlements file (referenced by the formula's re-signing step)
cp "${ENTITLEMENTS}" "${STAGE}/share/kanata/vm.entitlements"

# VERSION file
printf '%s\n' "${VERSION}" > "${STAGE}/VERSION"

# ---------------------------------------------------------------------------
# Assemble tarball (deterministic: --no-mac-metadata / fixed mtime)
# BSD tar and GNU tar use different flags, so we branch accordingly
# ---------------------------------------------------------------------------
echo "==> Compressing tarball..."

# BSD tar (macOS default) requires --mtime / COPYFILE_DISABLE
if tar --version 2>&1 | grep -q "bsdtar"; then
    COPYFILE_DISABLE=1 tar \
        -czf "${TARBALL}" \
        -C "${WORK_DIR}" \
        "${BUNDLE_NAME}"
else
    # GNU tar
    tar \
        --mtime="1970-01-01 00:00:00 UTC" \
        --owner=0 \
        --group=0 \
        --numeric-owner \
        -czf "${TARBALL}" \
        -C "${WORK_DIR}" \
        "${BUNDLE_NAME}"
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
TARBALL_SIZE="$(du -sh "${TARBALL}" | cut -f1)"
echo "==> bundle.sh: done"
echo "    output: ${TARBALL} (${TARBALL_SIZE})"
