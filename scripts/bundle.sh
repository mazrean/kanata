#!/usr/bin/env bash
# scripts/bundle.sh — 決定的リリース tarball 組立スクリプト
#
# 使い方:
#   bash scripts/bundle.sh <version> <release-dir>
#
# 引数:
#   $1  バージョン文字列 (例: v0.1.0)
#   $2  release ビルドディレクトリ (例: .build/arm64-apple-macosx/release)
#
# 前提 (呼び出し元が保証すること):
#   - $2/kanata, $2/kanata-pod-shim, $2/kanata-netd (署名済み)
#   - .artifacts/kernel/vmlinux
#   - .artifacts/nat-kernel/vmlinux
#   - .artifacts/gw-image/ (OCI layout ディレクトリ)
#   - .build/kanata-probe/kanata-probe
#   - signing/vm.entitlements
#
# 出力:
#   kanata-<version>-arm64-macos.tar.gz (カレントディレクトリ)
#
# ADR-0015 §Decision-1 のレイアウト:
#   kanata-<version>/
#   ├── bin/
#   │   ├── kanata
#   │   ├── kanata-pod-shim
#   │   └── kanata-netd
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
# 引数検証
# ---------------------------------------------------------------------------
if [ $# -ne 2 ]; then
    echo "ERROR: 引数が不正です。" >&2
    echo "使い方: $0 <version> <release-dir>" >&2
    exit 1
fi

VERSION="$1"
RELEASE_DIR="$2"

# バージョン形式の簡易チェック (v で始まることを要求)
case "$VERSION" in
    v*) ;;
    *)
        echo "ERROR: バージョンは 'v' で始まる必要があります (例: v0.1.0)。got: $VERSION" >&2
        exit 1
        ;;
esac

# ---------------------------------------------------------------------------
# パス定義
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
# 前提ファイルの存在確認
# ---------------------------------------------------------------------------
check_file() {
    if [ ! -f "$1" ]; then
        echo "ERROR: ファイルが見つかりません: $1" >&2
        exit 1
    fi
}

check_dir() {
    if [ ! -d "$1" ]; then
        echo "ERROR: ディレクトリが見つかりません: $1" >&2
        exit 1
    fi
}

check_file "${RELEASE_DIR}/kanata"
check_file "${RELEASE_DIR}/kanata-pod-shim"
check_file "${RELEASE_DIR}/kanata-netd"
check_file "${KERNEL_DEST}"
check_file "${NAT_KERNEL_DEST}"
check_dir  "${GW_IMAGE_DIR}"
check_file "${KANATA_PROBE_DEST}"
check_file "${ENTITLEMENTS}"

echo "==> bundle.sh: ${TARBALL} を組立中 (version=${VERSION})"

# ---------------------------------------------------------------------------
# 作業ディレクトリ: mktemp で決定的な一時領域を確保
# ---------------------------------------------------------------------------
WORK_DIR="$(mktemp -d)"
# スクリプト終了時に必ず削除する
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

STAGE="${WORK_DIR}/${BUNDLE_NAME}"

# ---------------------------------------------------------------------------
# ディレクトリ構造の作成
# ---------------------------------------------------------------------------
mkdir -p \
    "${STAGE}/bin" \
    "${STAGE}/kernel" \
    "${STAGE}/nat-kernel" \
    "${STAGE}/gw-image" \
    "${STAGE}/probe" \
    "${STAGE}/share/kanata"

# ---------------------------------------------------------------------------
# ファイルのコピー
# ---------------------------------------------------------------------------

# バイナリ (署名済み)
cp "${RELEASE_DIR}/kanata"         "${STAGE}/bin/kanata"
cp "${RELEASE_DIR}/kanata-pod-shim" "${STAGE}/bin/kanata-pod-shim"
cp "${RELEASE_DIR}/kanata-netd"    "${STAGE}/bin/kanata-netd"

# 実行ビットを保証
chmod 755 \
    "${STAGE}/bin/kanata" \
    "${STAGE}/bin/kanata-pod-shim" \
    "${STAGE}/bin/kanata-netd"

# 標準 kernel
cp "${KERNEL_DEST}" "${STAGE}/kernel/vmlinux"

# NAT kernel
cp "${NAT_KERNEL_DEST}" "${STAGE}/nat-kernel/vmlinux"

# gw OCI image (ディレクトリを再帰コピー)
cp -R "${GW_IMAGE_DIR}/." "${STAGE}/gw-image/"

# kanata-probe (静的 ARM64 Linux バイナリ)
cp "${KANATA_PROBE_DEST}" "${STAGE}/probe/kanata-probe"
chmod 755 "${STAGE}/probe/kanata-probe"

# entitlements ファイル (formula の再署名ステップが参照する)
cp "${ENTITLEMENTS}" "${STAGE}/share/kanata/vm.entitlements"

# VERSION ファイル
printf '%s\n' "${VERSION}" > "${STAGE}/VERSION"

# ---------------------------------------------------------------------------
# tarball 組立 (決定的: --no-mac-metadata / mtime 固定)
# GNU tar と BSD tar でフラグが異なるため分岐する
# ---------------------------------------------------------------------------
echo "==> tarball 圧縮中..."

# BSD tar (macOS 標準) は --mtime / COPYFILE_DISABLE が必要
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
# 完了報告
# ---------------------------------------------------------------------------
TARBALL_SIZE="$(du -sh "${TARBALL}" | cut -f1)"
echo "==> bundle.sh: 完了"
echo "    出力: ${TARBALL} (${TARBALL_SIZE})"
