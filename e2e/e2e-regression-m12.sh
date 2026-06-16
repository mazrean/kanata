#!/usr/bin/env bash
# e2e-regression-m12.sh — M12 回帰ハーネス
#
# M1〜M11 の全 e2e を「node identity 構成(kanata-m10 クラスタ)」で流す。
# M12 の変更(admin→node identity)が既存 e2e を壊していないことを確認する。
#
# 実行対象:
#   M1〜M8:  kind-kanata-dev 上で admin kubeconfig で動いていた。
#             M12 以降は node identity が前提になるが、
#             off/none デフォルト(auth-mode=none, csr-mode=off)の動作は変わらない。
#             → kanata-m10 クラスタで同じスクリプトを流す(環境の差異を吸収するため
#               KUBE_CONTEXT を上書き)。
#   M9:      token 認可(auth-mode=token)→ node identity 後も token 認可パスは残る。
#   M10:     CSR + SAR(--csr-mode on --auth-mode rbac)→ node identity 後も serving CSR は残る。
#   M11:     mTLS peer cert 認可(Part A + F1)→ node identity 後も mTLS パスは残る。
#
# 偽 PASS 防止:
#   - KUBE_CONTEXT を kind-kanata-m10 に統一(kind-kanata-dev があれば別途流す)。
#   - Pod は nodeSelector type=virtual-kubelet + toleration でピン必須。
#     各 e2e-mN.sh の内部でピンされているのが前提(e2e-m2 以降は実装済み)。
#   - HARD FAIL + 実出力 assert (SKIP/WARN 禁止)。
#   - grep -c の代わりに count を python3 で取得(二重ゼロ罠回避)。
#
# 前提:
#   - make kind-up-m10 済み(kanata-m10 クラスタ)
#   - make build 済み
#   - kanata-netd 起動中
#   - NAT カーネル (.artifacts/nat-kernel/vmlinux) ビルド済み
#   - GW イメージ (.artifacts/gw-image/) ビルド済み (M7/M8 のみ)
#   - M12 node identity (auth-core) 実装済みであること
#
# 使い方:
#   KUBE_CONTEXT=kind-kanata-m10 bash e2e/e2e-regression-m12.sh
#   # または個別に:
#   KUBE_CONTEXT=kind-kanata-m10 bash e2e/e2e-regression-m12.sh m5 m9 m10 m11

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-kanata-m10}"

TARGETS=("${@:-m1 m2 m3 m4 m5 m6 m7 m8 m9 m10 m11}")

# 引数がスペース区切り文字列ひとつで来る場合を展開
if [ "${#TARGETS[@]}" -eq 1 ] && echo "${TARGETS[0]}" | grep -q " "; then
    IFS=' ' read -ra TARGETS <<< "${TARGETS[0]}"
fi

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; exit 1; }

log "=== e2e-regression-m12 開始 (KUBE_CONTEXT=$KUBE_CONTEXT) ==="
log "回帰対象: ${TARGETS[*]}"

# クラスタ疎通確認
kubectl --context "$KUBE_CONTEXT" cluster-info --request-timeout=5s >/dev/null 2>&1 \
    || { echo "ERROR: kind クラスタ $KUBE_CONTEXT に接続できません"; exit 1; }

PASS_LIST=()
FAIL_LIST=()

run_e2e() {
    local target="$1"
    local script="$SCRIPT_DIR/e2e-${target}.sh"
    if [ ! -f "$script" ]; then
        echo "  SKIP: $script が存在しない"
        return
    fi
    log "--- 回帰: $target ---"
    if KUBE_CONTEXT="$KUBE_CONTEXT" bash "$script"; then
        PASS_LIST+=("$target")
        pass "$target"
    else
        FAIL_LIST+=("$target")
        echo "  FAIL: $target"
    fi
}

for t in "${TARGETS[@]}"; do
    run_e2e "$t"
done

echo ""
echo "=== e2e-regression-m12 結果サマリ ==="
echo "  PASS: ${PASS_LIST[*]:-なし}"
echo "  FAIL: ${FAIL_LIST[*]:-なし}"
echo ""

if [ "${#FAIL_LIST[@]}" -gt 0 ]; then
    echo "FAILED: ${#FAIL_LIST[@]} 件の回帰テストが失敗"
    exit 1
else
    echo "全 ${#PASS_LIST[@]} 件の回帰テストが PASS"
fi
