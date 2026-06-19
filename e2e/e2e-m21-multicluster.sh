#!/usr/bin/env bash
# e2e-m21-multicluster.sh — M21 受け入れテスト: named cluster の create/get/delete フロー
#
# 検証シナリオ:
#   T0: クリーンアップ + 前提確認
#   T1: kanata create cluster <name> — クラスタ作成
#       → ~/.kanata/clusters/<name>/cluster.json が生成される
#       → ~/.kanata/clusters/<name>/admin.kubeconfig が生成される
#       → ~/.kube/config に context "kanata-<name>" が非破壊追記される
#   T2: kanata get clusters — クラスタ一覧に <name> が表示される
#   T3: ~/.kube/config に context "kanata-<name>" が存在する確認
#   T4: kubectl --context kanata-<name> cluster-info 到達確認
#       ※ VM/CP 起動待ち (CP_BOOT_TIMEOUT まで待機)
#       【実機要】vmnet/launchd が利用可能な環境でのみ実行
#   T5: kubectl --context kanata-<name> get nodes で Node Ready 確認
#       【実機要】
#   T6: 複数クラスタ — 2 本目 kanata create cluster <name2>
#       → kanata get clusters に両方表示される
#       → kubectl --context kanata-<name2> が通る
#       【実機要】
#   T7: kanata delete cluster <name> --force — クラスタ削除
#       → ~/.kanata/clusters/<name>/ が消える
#       → ~/.kube/config から kanata-<name> context が消える
#   T8: kanata delete cluster <name2> --force (実機のみ)
#   Tn: クリーンアップ (EXIT トラップ)
#
# 自動 vs 実機分類:
#   【自動可】T0/T1/T2/T3/T7: ファイルシステム・kubeconfig 操作、launchd 不要
#             DRY_RUN=1 でも検証できる（launchd bootstrap はスキップ）
#   【実機要】T4/T5/T6: vmnet + launchd によるプロセス起動 / kubectl 到達性
#             KANATA_E2E_HARDWARE=1 のときのみ実行
#
# 前提:
#   - make build 済み (または KANATA_BIN 環境変数でバイナリを指定)
#   - 実機テスト時: kanata-netd が起動中 + vmnet 固定 IP セグメントが使用可能
#   - 実機テスト時: ~/Library/Logs/kanata-<name>.log へのアクセス権
#
# 環境変数:
#   KANATA_BIN            kanata バイナリ (デフォルト: リポジトリ .build/ 以下)
#   CLUSTER_NAME          テスト用クラスタ名 (デフォルト: e2e-test)
#   CLUSTER_NAME2         2 本目クラスタ名 (デフォルト: e2e-test2)
#   KUBE_CONFIG           マージ先 kubeconfig (デフォルト: ~/.kube/config)
#   CP_BOOT_TIMEOUT       CP VM 起動待ち最大秒数 (デフォルト: 300)
#   READY_TIMEOUT         Node Ready 待ち最大秒数 (デフォルト: 180)
#   KANATA_E2E_HARDWARE   1 なら実機テスト (T4/T5/T6/T8) を実行。デフォルト: 0
#
# 実機テスト実行例:
#   sudo KANATA_E2E_HARDWARE=1 bash e2e/e2e-m21-multicluster.sh
#
# 自動テストのみ実行例 (CI 等):
#   bash e2e/e2e-m21-multicluster.sh
#   # または
#   KANATA_E2E_HARDWARE=0 bash e2e/e2e-m21-multicluster.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-e2e-test}"
CLUSTER_NAME2="${CLUSTER_NAME2:-e2e-test2}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
READY_TIMEOUT="${READY_TIMEOUT:-180}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
LOG_FILE="/tmp/kanata-e2e-m21-${CLUSTER_NAME}.log"
LOG_FILE2="/tmp/kanata-e2e-m21-${CLUSTER_NAME2}.log"

# 既存 kubeconfig のバックアップパス (テスト後復元)
KUBE_CONFIG_BACKUP=""

# ---------------------------------------------------------------------------
# ユーティリティ
# ---------------------------------------------------------------------------
log()  { echo "[$(date '+%H:%M:%S')] $*"; }
pass() { echo "  PASS: $*"; }
fail() {
    echo "  FAIL: $*"
    dump_diagnostics
    exit 1
}

skip() { echo "  SKIP: $* (KANATA_E2E_HARDWARE=0)"; }

dump_diagnostics() {
    echo ""
    echo "=== 診断情報 ==="
    echo "--- kanata ログ ($LOG_FILE, 最終 200 行) ---"
    tail -200 "$LOG_FILE" 2>/dev/null || echo "(ログなし)"
    echo ""
    echo "--- ~/.kube/config ---"
    cat "$KUBE_CONFIG" 2>/dev/null || echo "(ファイルなし)"
    echo ""
    echo "--- ~/.kanata/clusters/ ---"
    ls -la "$CLUSTERS_ROOT/" 2>/dev/null || echo "(ディレクトリなし)"
    echo ""
}

cleanup() {
    log "クリーンアップ中..."

    # 作成したクラスタを強制削除（失敗は無視）
    if [ -d "$CLUSTERS_ROOT/$CLUSTER_NAME" ]; then
        log "  クラスタ削除: $CLUSTER_NAME"
        "$KANATA_BIN" delete cluster "$CLUSTER_NAME" --force 2>/dev/null || true
    fi
    if [ -d "$CLUSTERS_ROOT/$CLUSTER_NAME2" ]; then
        log "  クラスタ削除: $CLUSTER_NAME2"
        "$KANATA_BIN" delete cluster "$CLUSTER_NAME2" --force 2>/dev/null || true
    fi

    # ~/.kube/config をバックアップから復元
    if [ -n "$KUBE_CONFIG_BACKUP" ] && [ -f "$KUBE_CONFIG_BACKUP" ]; then
        log "  ~/.kube/config を復元"
        cp "$KUBE_CONFIG_BACKUP" "$KUBE_CONFIG"
        rm -f "$KUBE_CONFIG_BACKUP"
    elif [ -n "$KUBE_CONFIG_BACKUP" ]; then
        rm -f "$KUBE_CONFIG" 2>/dev/null || true
    fi

    log "クリーンアップ完了"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# T0: クリーンアップ + 前提確認
# ---------------------------------------------------------------------------
log "T0: クリーンアップ + 前提確認"

[ -x "$KANATA_BIN" ] \
    || fail "T0: kanata バイナリが見つからない: $KANATA_BIN (make build を実行してください)"

# 残留クラスタを事前削除（冪等性確保）
if [ -d "$CLUSTERS_ROOT/$CLUSTER_NAME" ]; then
    log "  残留クラスタを削除: $CLUSTER_NAME"
    "$KANATA_BIN" delete cluster "$CLUSTER_NAME" --force 2>/dev/null || \
        rm -rf "$CLUSTERS_ROOT/$CLUSTER_NAME"
fi
if [ -d "$CLUSTERS_ROOT/$CLUSTER_NAME2" ]; then
    log "  残留クラスタを削除: $CLUSTER_NAME2"
    "$KANATA_BIN" delete cluster "$CLUSTER_NAME2" --force 2>/dev/null || \
        rm -rf "$CLUSTERS_ROOT/$CLUSTER_NAME2"
fi

# ~/.kube/config を退避（テスト後に復元）
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-m21-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  既存 ~/.kube/config をバックアップ: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"
    log "  ~/.kube/config は存在しない（テスト後に削除する）"
fi

pass "T0: 前提確認完了"

# ---------------------------------------------------------------------------
# T1: kanata create cluster <name>
# ---------------------------------------------------------------------------
log "T1: kanata create cluster $CLUSTER_NAME"

"$KANATA_BIN" create cluster "$CLUSTER_NAME"

# cluster.json が生成されたことを確認
[ -f "$CLUSTERS_ROOT/$CLUSTER_NAME/cluster.json" ] \
    || fail "T1: cluster.json が生成されていない: $CLUSTERS_ROOT/$CLUSTER_NAME/cluster.json"

# admin.kubeconfig が生成されたことを確認
[ -f "$CLUSTERS_ROOT/$CLUSTER_NAME/admin.kubeconfig" ] \
    || fail "T1: admin.kubeconfig が生成されていない: $CLUSTERS_ROOT/$CLUSTER_NAME/admin.kubeconfig"

pass "T1: kanata create cluster $CLUSTER_NAME"

# ---------------------------------------------------------------------------
# T2: kanata get clusters に <name> が表示される
# ---------------------------------------------------------------------------
log "T2: kanata get clusters — $CLUSTER_NAME が一覧に表示される"

GET_OUTPUT="$("$KANATA_BIN" get clusters)"
echo "$GET_OUTPUT"

echo "$GET_OUTPUT" | grep -q "$CLUSTER_NAME" \
    || fail "T2: kanata get clusters に $CLUSTER_NAME が表示されない"

pass "T2: kanata get clusters に $CLUSTER_NAME を確認"

# ---------------------------------------------------------------------------
# T3: ~/.kube/config に context "kanata-<name>" が存在する
# ---------------------------------------------------------------------------
log "T3: ~/.kube/config に context kanata-$CLUSTER_NAME が存在する"

[ -f "$KUBE_CONFIG" ] \
    || fail "T3: ~/.kube/config が存在しない"

grep -q "kanata-$CLUSTER_NAME" "$KUBE_CONFIG" \
    || fail "T3: ~/.kube/config に kanata-$CLUSTER_NAME コンテキストが追記されていない"

# current-context が変更されていないことを確認（バックアップと比較）
if [ -s "$KUBE_CONFIG_BACKUP" ]; then
    PREV_CONTEXT="$(grep 'current-context:' "$KUBE_CONFIG_BACKUP" | awk '{print $2}')"
    CURR_CONTEXT="$(grep 'current-context:' "$KUBE_CONFIG" | awk '{print $2}')"
    if [ "$PREV_CONTEXT" != "$CURR_CONTEXT" ]; then
        fail "T3: current-context が変更された: $PREV_CONTEXT -> $CURR_CONTEXT (非破壊マージ違反)"
    fi
    log "  current-context 不変: ${CURR_CONTEXT:-<empty>}"
fi

pass "T3: ~/.kube/config に kanata-$CLUSTER_NAME context を確認"

# ---------------------------------------------------------------------------
# T4: kubectl --context kanata-<name> cluster-info 到達確認 [実機要]
# ---------------------------------------------------------------------------
log "T4: kubectl --context kanata-$CLUSTER_NAME cluster-info 到達確認"

if [ "$KANATA_E2E_HARDWARE" = "1" ]; then
    log "  CP VM 起動待ち (最大 ${CP_BOOT_TIMEOUT}s)"
    elapsed=0
    while [ "$elapsed" -lt "$CP_BOOT_TIMEOUT" ]; do
        if kubectl --context "kanata-$CLUSTER_NAME" cluster-info \
                --request-timeout=5s >/dev/null 2>&1; then
            break
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done

    kubectl --context "kanata-$CLUSTER_NAME" cluster-info --request-timeout=5s \
        || fail "T4: kubectl --context kanata-$CLUSTER_NAME cluster-info タイムアウト (${CP_BOOT_TIMEOUT}s)"

    pass "T4: kubectl --context kanata-$CLUSTER_NAME cluster-info 成功"
else
    skip "T4: kubectl cluster-info (KANATA_E2E_HARDWARE=0)"
fi

# ---------------------------------------------------------------------------
# T5: kubectl --context kanata-<name> get nodes で Node Ready 確認 [実機要]
# ---------------------------------------------------------------------------
log "T5: kubectl --context kanata-$CLUSTER_NAME get nodes (Node Ready)"

if [ "$KANATA_E2E_HARDWARE" = "1" ]; then
    log "  Node Ready 待機 (最大 ${READY_TIMEOUT}s)"
    elapsed=0
    while [ "$elapsed" -lt "$READY_TIMEOUT" ]; do
        READY="$(kubectl --context "kanata-$CLUSTER_NAME" \
            get nodes --no-headers 2>/dev/null | grep -c 'Ready' || true)"
        if [ "$READY" -ge 1 ]; then
            break
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done

    READY="$(kubectl --context "kanata-$CLUSTER_NAME" \
        get nodes --no-headers 2>/dev/null | grep -c 'Ready' || true)"
    [ "$READY" -ge 1 ] \
        || fail "T5: Node Ready タイムアウト (${READY_TIMEOUT}s) — context: kanata-$CLUSTER_NAME"

    pass "T5: kubectl --context kanata-$CLUSTER_NAME get nodes — Node Ready 確認"
else
    skip "T5: Node Ready 確認 (KANATA_E2E_HARDWARE=0)"
fi

# ---------------------------------------------------------------------------
# T6: 2 本目クラスタ — kanata create cluster <name2> [実機要]
# ---------------------------------------------------------------------------
log "T6: 複数クラスタ — kanata create cluster $CLUSTER_NAME2"

if [ "$KANATA_E2E_HARDWARE" = "1" ]; then
    "$KANATA_BIN" create cluster "$CLUSTER_NAME2"

    [ -f "$CLUSTERS_ROOT/$CLUSTER_NAME2/cluster.json" ] \
        || fail "T6: $CLUSTER_NAME2 の cluster.json が生成されない"

    GET_OUTPUT2="$("$KANATA_BIN" get clusters)"
    echo "$GET_OUTPUT2" | grep -q "$CLUSTER_NAME" \
        || fail "T6: kanata get clusters に $CLUSTER_NAME が消えた"
    echo "$GET_OUTPUT2" | grep -q "$CLUSTER_NAME2" \
        || fail "T6: kanata get clusters に $CLUSTER_NAME2 が表示されない"

    # 2 本目のコンテキストも kubeconfig に追記される
    grep -q "kanata-$CLUSTER_NAME2" "$KUBE_CONFIG" \
        || fail "T6: ~/.kube/config に kanata-$CLUSTER_NAME2 が追記されない"

    log "  2 本目クラスタの Node Ready 待機 (最大${READY_TIMEOUT}s)"
    elapsed=0
    while [ "$elapsed" -lt "$READY_TIMEOUT" ]; do
        READY="$(kubectl --context "kanata-$CLUSTER_NAME2" \
            get nodes --no-headers 2>/dev/null | grep -c 'Ready' || true)"
        if [ "$READY" -ge 1 ]; then
            break
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done

    READY="$(kubectl --context "kanata-$CLUSTER_NAME2" \
        get nodes --no-headers 2>/dev/null | grep -c 'Ready' || true)"
    [ "$READY" -ge 1 ] \
        || fail "T6: $CLUSTER_NAME2 Node Ready タイムアウト (${READY_TIMEOUT}s)"

    pass "T6: 2 クラスタ同時稼働・kubectl --context kanata-$CLUSTER_NAME2 get nodes 確認"
else
    skip "T6: 複数クラスタ同時稼働 (KANATA_E2E_HARDWARE=0)"
fi

# ---------------------------------------------------------------------------
# T7: kanata delete cluster <name> --force — クラスタ削除
# ---------------------------------------------------------------------------
log "T7: kanata delete cluster $CLUSTER_NAME --force"

"$KANATA_BIN" delete cluster "$CLUSTER_NAME" --force

# stateDir が削除されたことを確認
[ ! -d "$CLUSTERS_ROOT/$CLUSTER_NAME" ] \
    || fail "T7: stateDir が残っている: $CLUSTERS_ROOT/$CLUSTER_NAME"

# ~/.kube/config から kanata-<name> コンテキストが消えたことを確認
if grep -q "kanata-$CLUSTER_NAME" "$KUBE_CONFIG" 2>/dev/null; then
    # kanata-CLUSTER_NAME2 という別名が存在する可能性を除外して検証
    # CLUSTER_NAME が e2e-test で CLUSTER_NAME2 が e2e-test2 のような場合に誤判定を防ぐ
    if grep "kanata-${CLUSTER_NAME}[^0-9a-z-]" "$KUBE_CONFIG" 2>/dev/null | grep -qv "kanata-${CLUSTER_NAME}[0-9a-z-]"; then
        fail "T7: ~/.kube/config から kanata-$CLUSTER_NAME context が消えていない"
    fi
fi

pass "T7: kanata delete cluster $CLUSTER_NAME 完了"

# ---------------------------------------------------------------------------
# T8: 2 本目クラスタ削除 [実機のみ]
# ---------------------------------------------------------------------------
log "T8: kanata delete cluster $CLUSTER_NAME2 --force"

if [ "$KANATA_E2E_HARDWARE" = "1" ]; then
    "$KANATA_BIN" delete cluster "$CLUSTER_NAME2" --force

    [ ! -d "$CLUSTERS_ROOT/$CLUSTER_NAME2" ] \
        || fail "T8: stateDir が残っている: $CLUSTERS_ROOT/$CLUSTER_NAME2"

    pass "T8: kanata delete cluster $CLUSTER_NAME2 完了"
else
    skip "T8: $CLUSTER_NAME2 削除 (KANATA_E2E_HARDWARE=0)"
fi

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log "全テスト完了"
echo ""
echo "=== RESULT: PASS ==="
