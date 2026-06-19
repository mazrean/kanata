#!/usr/bin/env bash
# e2e-m1.sh — M1 受け入れテスト
#
# 検証シナリオ:
#   T1: クリーンな状態から kanata を起動し、Node が Ready になるまでの秒数を計測
#   T2: Node のラベル / taint / declaredFeatures / kubeletDaemonEndpointPort を assert
#   T3: kanata に SIGTERM を送り、Node が NotReady になるまでの秒数を計測
#   T4: kanata を再起動し、Node が再び Ready になるまでの秒数を計測
#
# 前提:
#   - make build 済み (.build/arm64-apple-macosx/debug/kanata が存在)
#   - kind クラスタ kind-kanata-dev が起動中
#   - KUBECONFIG または ~/.kube/config に kind-kanata-dev context がある
#
# 環境変数:
#   KANATA_BIN       kanata バイナリパス (default: .build/arm64-apple-macosx/debug/kanata)
#   KUBE_CONTEXT     kubectl context (default: kind-kanata-dev)
#   KUBELET_PORT     kubelet ポート (default: 10250)
#   READY_TIMEOUT    T1/T4 の Ready 待ちタイムアウト秒 (default: 60)
#   NOTREADY_TIMEOUT T3 の NotReady 待ちタイムアウト秒 (default: 60)

set -euo pipefail

# ---------------------------------------------------------------------------
# 設定
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-kanata-dev}"
KUBELET_PORT="${KUBELET_PORT:-10250}"
READY_TIMEOUT="${READY_TIMEOUT:-60}"
NOTREADY_TIMEOUT="${NOTREADY_TIMEOUT:-60}"
# Kubernetes node name: RFC 1123 subdomain (lowercase)
NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m1.log"
KANATA_PID=""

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

kubectl_e2e() {
  kubectl --context "$KUBE_CONTEXT" "$@"
}

dump_diagnostics() {
  echo ""
  echo "=== 診断情報 ==="
  echo "--- kanata ログ (最終 50 行) ---"
  tail -50 "$LOG_FILE" 2>/dev/null || echo "(ログなし)"
  echo ""
  echo "--- Node 状態 ---"
  kubectl_e2e get node "$NODE_NAME" -o yaml 2>/dev/null || echo "(Node なし)"
  echo ""
  echo "--- Lease 状態 ---"
  kubectl_e2e get lease "$NODE_NAME" -n kube-node-lease -o yaml 2>/dev/null || echo "(Lease なし)"
  echo "=== 診断情報 終 ==="
}

# kanata を停止する
stop_kanata() {
  if [ -n "$KANATA_PID" ] && kill -0 "$KANATA_PID" 2>/dev/null; then
    log "kanata (PID=$KANATA_PID) を停止"
    kill -TERM "$KANATA_PID" 2>/dev/null || true
    # 最大 10 秒待つ
    for _ in $(seq 1 20); do
      kill -0 "$KANATA_PID" 2>/dev/null || break
      sleep 0.5
    done
    # 残っていれば KILL
    kill -0 "$KANATA_PID" 2>/dev/null && kill -9 "$KANATA_PID" 2>/dev/null || true
    KANATA_PID=""
  fi
}

# Node と Lease をクリーンアップ
cleanup_node() {
  log "既存 Node / Lease を削除 (存在しない場合は無視)"
  kubectl_e2e delete node "$NODE_NAME" --ignore-not-found 2>/dev/null || true
  kubectl_e2e delete lease "$NODE_NAME" -n kube-node-lease --ignore-not-found 2>/dev/null || true
  # apiserver が反映するまで少し待つ
  sleep 2
}

# kanata を起動してバックグラウンドで走らせる
start_kanata() {
  log "kanata 起動: $KANATA_BIN"
  rm -f "$LOG_FILE"
  "$KANATA_BIN" run-node \
    --node-name "$NODE_NAME" \
    --kube-context "$KUBE_CONTEXT" \
    --kubelet-port "$KUBELET_PORT" \
    > "$LOG_FILE" 2>&1 &
  KANATA_PID=$!
  log "  PID=$KANATA_PID, ログ: $LOG_FILE"
}

# Node が指定の Ready ステータスになるまでポーリングする
# $1: "True" or "False"
# $2: タイムアウト秒
# 戻り値: 実際に待った秒数を stdout に出力
wait_for_ready_status() {
  local want_status="$1"
  local timeout_sec="$2"
  local elapsed=0
  local interval=2

  while [ "$elapsed" -lt "$timeout_sec" ]; do
    local status
    status=$(kubectl_e2e get node "$NODE_NAME" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    if [ "$status" = "$want_status" ]; then
      echo "$elapsed"
      return 0
    fi
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  echo "$timeout_sec"
  return 1
}

# ---------------------------------------------------------------------------
# EXIT トラップ: kanata を必ず停止する
# ---------------------------------------------------------------------------
trap 'stop_kanata' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m1 開始 ==="
log "NODE_NAME=$NODE_NAME, KUBE_CONTEXT=$KUBE_CONTEXT, KUBELET_PORT=$KUBELET_PORT"

if [ ! -f "$KANATA_BIN" ]; then
  echo "ERROR: kanata バイナリが見つかりません: $KANATA_BIN"
  echo "  -> make build を先に実行してください"
  exit 1
fi

kubectl_e2e cluster-info --request-timeout=5s > /dev/null 2>&1 || {
  echo "ERROR: kind クラスタ $KUBE_CONTEXT に接続できません"
  echo "  -> make kind-up を先に実行してください"
  exit 1
}

# ---------------------------------------------------------------------------
# T0: 既存プロセス・Node のクリーンアップ
# ---------------------------------------------------------------------------
log "T0: クリーンアップ"
stop_kanata
cleanup_node
pass "T0: クリーンアップ完了"

# ---------------------------------------------------------------------------
# T1: Ready 遷移 (タイムアウト: ${READY_TIMEOUT}s)
# ---------------------------------------------------------------------------
log "T1: kanata 起動 → Node Ready 待ち (timeout=${READY_TIMEOUT}s)"
start_kanata

ready_elapsed=0
if ! ready_elapsed=$(wait_for_ready_status "True" "$READY_TIMEOUT"); then
  fail "T1: Node が ${READY_TIMEOUT}s 以内に Ready にならなかった (elapsed=${ready_elapsed}s)"
fi
pass "T1: Node Ready — ${ready_elapsed}s で到達"

# ---------------------------------------------------------------------------
# T2: Node アサーション
# ---------------------------------------------------------------------------
log "T2: Node アサーション"

# labels
label_os=$(kubectl_e2e get node "$NODE_NAME" -o jsonpath='{.metadata.labels.kubernetes\.io/os}' 2>/dev/null || echo "")
label_arch=$(kubectl_e2e get node "$NODE_NAME" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}' 2>/dev/null || echo "")
label_type=$(kubectl_e2e get node "$NODE_NAME" -o jsonpath='{.metadata.labels.type}' 2>/dev/null || echo "")

[ "$label_os" = "linux" ]   || fail "T2: labels[kubernetes.io/os] = '$label_os' (want: linux)"
[ "$label_arch" = "arm64" ] || fail "T2: labels[kubernetes.io/arch] = '$label_arch' (want: arm64)"
[ "$label_type" = "virtual-kubelet" ] || fail "T2: labels[type] = '$label_type' (want: virtual-kubelet)"
pass "T2: labels OK (os=$label_os, arch=$label_arch, type=$label_type)"

# taint
taint_key=$(kubectl_e2e get node "$NODE_NAME" \
  -o jsonpath='{.spec.taints[?(@.key=="virtual-kubelet.io/provider")].key}' 2>/dev/null || echo "")
taint_effect=$(kubectl_e2e get node "$NODE_NAME" \
  -o jsonpath='{.spec.taints[?(@.key=="virtual-kubelet.io/provider")].effect}' 2>/dev/null || echo "")
[ "$taint_key" = "virtual-kubelet.io/provider" ] || fail "T2: taint key 未設定 (got: '$taint_key')"
[ "$taint_effect" = "NoSchedule" ] || fail "T2: taint effect = '$taint_effect' (want: NoSchedule)"
pass "T2: taint OK (key=$taint_key, effect=$taint_effect)"

# declaredFeatures
declared=$(kubectl_e2e get node "$NODE_NAME" \
  -o jsonpath='{.status.declaredFeatures}' 2>/dev/null || echo "")
echo "$declared" | grep -q "ExtendWebSocketsToKubelet" \
  || fail "T2: declaredFeatures に ExtendWebSocketsToKubelet がない (got: '$declared')"
pass "T2: declaredFeatures OK ($declared)"

# kubelet port
port=$(kubectl_e2e get node "$NODE_NAME" \
  -o jsonpath='{.status.daemonEndpoints.kubeletEndpoint.Port}' 2>/dev/null || echo "")
[ "$port" = "$KUBELET_PORT" ] || fail "T2: kubeletEndpoint.Port = '$port' (want: $KUBELET_PORT)"
pass "T2: kubeletEndpoint.Port OK ($port)"

# ---------------------------------------------------------------------------
# T3: SIGTERM → NotReady
# ---------------------------------------------------------------------------
log "T3: kanata に SIGTERM → Node NotReady 待ち (timeout=${NOTREADY_TIMEOUT}s)"

kill -TERM "$KANATA_PID" 2>/dev/null || fail "T3: SIGTERM 送信失敗 (PID=$KANATA_PID)"

notready_elapsed=0
if ! notready_elapsed=$(wait_for_ready_status "False" "$NOTREADY_TIMEOUT"); then
  fail "T3: Node が ${NOTREADY_TIMEOUT}s 以内に NotReady にならなかった (elapsed=${notready_elapsed}s)"
fi
KANATA_PID=""  # 正常終了済みのため EXIT トラップで kill しない
pass "T3: Node NotReady — ${notready_elapsed}s で到達"

# ---------------------------------------------------------------------------
# T4: 再起動 → Ready 復帰
# ---------------------------------------------------------------------------
log "T4: kanata 再起動 → Node Ready 復帰 (timeout=${READY_TIMEOUT}s)"

# Lease と Node は残っているはず。再起動で既存 Node を引き継ぐ。
start_kanata

ready2_elapsed=0
if ! ready2_elapsed=$(wait_for_ready_status "True" "$READY_TIMEOUT"); then
  fail "T4: 再起動後 Node が ${READY_TIMEOUT}s 以内に Ready に戻らなかった (elapsed=${ready2_elapsed}s)"
fi
pass "T4: Node Ready 復帰 — ${ready2_elapsed}s で到達"

# ---------------------------------------------------------------------------
# 後片付け
# ---------------------------------------------------------------------------
log "後片付け: kanata 停止 → Node / Lease 削除"
stop_kanata
cleanup_node

# ---------------------------------------------------------------------------
# 結果サマリ
# ---------------------------------------------------------------------------
echo ""
echo "=== e2e-m1 全テスト PASS ==="
echo "  T1 Ready:          ${ready_elapsed}s"
echo "  T2 Node asserts:   PASS (labels / taint / declaredFeatures / kubeletPort)"
echo "  T3 NotReady:       ${notready_elapsed}s"
echo "  T4 Ready 復帰:     ${ready2_elapsed}s"
echo ""
