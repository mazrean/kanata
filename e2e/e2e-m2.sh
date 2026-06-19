#!/usr/bin/env bash
# e2e-m2.sh — M2 受け入れテスト
#
# 検証シナリオ:
#   T0: クリーンアップ (netd 起動確認 / 既存 Pod・Node・Lease を削除)
#   T1: kanata 起動 → Node Ready
#   T2: nginx Pod を apply (toleration + nodeSelector)
#   T3: Pod Running + Pod IP (POD_TIMEOUT s 以内; 初回は pull 込みで延長)
#   T4: Mac から Pod IP に curl → nginx 応答
#   T5: kanata を kill -9 → 再起動 → Pod Running のまま (restartCount 不変・podIP 不変)
#   T6: kubectl delete pod → Pod 削除完了 + shim プロセス消滅を assert
#
# 前提:
#   - make build 済み (.build/arm64-apple-macosx/debug/kanata が存在)
#   - kanata-netd が起動中 (launchctl または手動)
#   - kind クラスタ kind-kanata-dev が起動中
#   - KUBECONFIG または ~/.kube/config に kind-kanata-dev context がある
#
# 環境変数:
#   KANATA_BIN        kanata バイナリパス (default: .build/arm64-apple-macosx/debug/kanata)
#   SHIM_BIN          kanata-pod-shim バイナリパス (default: 同ディレクトリの kanata-pod-shim)
#   KERNEL_PATH       Linux カーネルパス (default: .artifacts/kernel/vmlinux)
#   ARTIFACTS_DIR     OCI イメージキャッシュ・rootfs ディレクトリ (default: .artifacts)
#   RUN_DIR           shim ソケット・PID ファイルディレクトリ (default: ~/.kanata/run)
#   POD_SUBNET        vmnet サブネット (default: 192.168.200.0)
#   NETD_SERVICE      kanata-netd Mach service 名 (default: io.kanata.netd)
#   KUBE_CONTEXT      kubectl context (default: kind-kanata-dev)
#   KUBELET_PORT      kubelet ポート (default: 10250)
#   READY_TIMEOUT     Node Ready 待ちタイムアウト秒 (default: 60)
#   POD_TIMEOUT       Pod Running 待ちタイムアウト秒 (default: 300; 初回 pull 込み)
#   DELETE_TIMEOUT    Pod 削除完了 待ちタイムアウト秒 (default: 60)
#   TEST_POD_NS       テスト Pod の namespace (default: default)
#   TEST_POD_NAME     テスト Pod 名 (default: e2e-m2-nginx)
#   TEST_IMAGE        テスト用コンテナイメージ (default: nginx:1.27-alpine)

set -euo pipefail

# ---------------------------------------------------------------------------
# 設定
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
SHIM_BIN="${SHIM_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata-pod-shim}"
KERNEL_PATH="${KERNEL_PATH:-$REPO_ROOT/.artifacts/kernel/vmlinux}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$REPO_ROOT/.artifacts}"
RUN_DIR="${RUN_DIR:-$HOME/.kanata/run}"
POD_SUBNET="${POD_SUBNET:-192.168.210.0}"
NETD_SERVICE="${NETD_SERVICE:-io.kanata.netd}"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-kanata-dev}"
KUBELET_PORT="${KUBELET_PORT:-10250}"
READY_TIMEOUT="${READY_TIMEOUT:-60}"
POD_TIMEOUT="${POD_TIMEOUT:-300}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-90}"
TEST_POD_NS="${TEST_POD_NS:-default}"
TEST_POD_NAME="${TEST_POD_NAME:-e2e-m2-nginx}"
TEST_IMAGE="${TEST_IMAGE:-nginx:1.27-alpine}"

# Kubernetes node name: RFC 1123 subdomain (lowercase)
NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m2.log"
NETD_LOG_FILE="/tmp/kanata-netd-e2e.log"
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
  echo "--- kanata ログ (最終 150 行) ---"
  tail -150 "$LOG_FILE" 2>/dev/null || echo "(ログなし)"
  echo ""
  echo "--- kanata-netd ログ (最終 30 行) ---"
  tail -30 "$NETD_LOG_FILE" 2>/dev/null || echo "(ログなし)"
  echo "  (または: log show --predicate 'process == \"kanata-netd\"' --last 5m)"
  echo ""
  echo "--- shim プロセス ---"
  pgrep -la kanata-pod-shim 2>/dev/null || echo "(shim プロセスなし)"
  echo ""
  echo "--- run-dir 内容 ---"
  ls -la "$RUN_DIR" 2>/dev/null || echo "($RUN_DIR なし)"
  echo ""
  echo "--- Pod 状態 ---"
  kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" -o yaml 2>/dev/null || echo "(Pod なし)"
  echo ""
  echo "--- kubectl describe pod ---"
  kubectl_e2e describe pod "$TEST_POD_NAME" -n "$TEST_POD_NS" 2>/dev/null || echo "(Pod なし)"
  echo ""
  echo "--- Node 状態 ---"
  kubectl_e2e get node "$NODE_NAME" -o yaml 2>/dev/null || echo "(Node なし)"
  echo "=== 診断情報 終 ==="
}

# kanata を停止する
# 注意: pkill -f でパターン部分一致すると kanata-netd まで SIGKILL してしまう。
# バイナリパスで完全一致させるか、記録した PID だけを使う。
stop_kanata() {
  if [ -n "$KANATA_PID" ] && kill -0 "$KANATA_PID" 2>/dev/null; then
    log "kanata (PID=$KANATA_PID) を停止"
    kill -TERM "$KANATA_PID" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$KANATA_PID" 2>/dev/null || break
      sleep 0.5
    done
    kill -0 "$KANATA_PID" 2>/dev/null && kill -9 "$KANATA_PID" 2>/dev/null || true
    KANATA_PID=""
  fi
  # 残存する kanata プロセスを終了: KANATA_BIN の絶対パスで完全一致させて
  # kanata-netd を巻き込まないようにする。
  # pgrep -xf はコマンドライン全体の完全一致ではなく正規表現なので、
  # バイナリパスを先頭に固定するパターンを使う。
  local kanata_pids
  kanata_pids=$(pgrep -f "^${KANATA_BIN} " 2>/dev/null || true)
  if [ -n "$kanata_pids" ]; then
    echo "$kanata_pids" | xargs kill -9 2>/dev/null || true
  fi
  # ポート 10250 を保持するプロセスが kanata であることを確認してから終了する。
  # kanata-netd は別ポートを使うので通常は該当しないが、念のためコマンド名を確認。
  local port_pids
  port_pids=$(lsof -ti :"$KUBELET_PORT" 2>/dev/null || true)
  if [ -n "$port_pids" ]; then
    for pid in $port_pids; do
      local cmdname
      cmdname=$(ps -o comm= -p "$pid" 2>/dev/null || echo "")
      # kanata-netd は絶対に kill しない
      if [ "$cmdname" = "kanata-netd" ]; then
        log "  WARNING: port $KUBELET_PORT を kanata-netd が保持 — skip"
        continue
      fi
      kill -9 "$pid" 2>/dev/null || true
    done
  fi
}

# Node と Lease をクリーンアップ
# --force --grace-period=0 を付けて node 上の pods の graceful termination 待ちを回避する
cleanup_node() {
  log "既存 Node / Lease を削除 (存在しない場合は無視)"
  kubectl_e2e delete node "$NODE_NAME" --ignore-not-found --force --grace-period=0 2>/dev/null || true
  kubectl_e2e delete lease "$NODE_NAME" -n kube-node-lease --ignore-not-found 2>/dev/null || true
  sleep 2
}

# テスト Pod をクリーンアップ
# --force --grace-period=0 を付けてスタックした Terminating Pod も強制削除する。
# kanata が落ちていると Pod が Terminating のままスタックするため必須。
cleanup_pod() {
  kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
}

# 孤児 kanata-pod-shim プロセスをすべて終了する
# T0 クリーンアップで呼び出し、前回の e2e 実行で残ったプロセスを除去する
cleanup_orphan_shims() {
  local shim_pids
  shim_pids=$(pgrep -x kanata-pod-shim 2>/dev/null || true)
  if [ -n "$shim_pids" ]; then
    log "  孤児 shim プロセスを終了: $shim_pids"
    echo "$shim_pids" | xargs kill -9 2>/dev/null || true
    sleep 1
  fi
}

# kanata を起動してバックグラウンドで走らせる
start_kanata() {
  log "kanata 起動: $KANATA_BIN"
  "$KANATA_BIN" run-node \
    --node-name     "$NODE_NAME" \
    --kube-context  "$KUBE_CONTEXT" \
    --kubelet-port  "$KUBELET_PORT" \
    --shim-binary   "$SHIM_BIN" \
    --kernel-path   "$KERNEL_PATH" \
    --artifacts-dir "$ARTIFACTS_DIR" \
    --run-dir       "$RUN_DIR" \
    --pod-subnet    "$POD_SUBNET" \
    --netd-service  "$NETD_SERVICE" \
    >> "$LOG_FILE" 2>&1 &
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

# Pod が指定 phase になるまでポーリングする
wait_for_pod_phase() {
  local want_phase="$1"
  local timeout_sec="$2"
  local elapsed=0
  local interval=3

  while [ "$elapsed" -lt "$timeout_sec" ]; do
    local phase
    phase=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ "$phase" = "$want_phase" ]; then
      echo "$elapsed"
      return 0
    fi
    # Failed は即失敗にする
    if [ "$phase" = "Failed" ]; then
      echo "$elapsed"
      return 2
    fi
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  echo "$timeout_sec"
  return 1
}

# Pod が削除されるまでポーリングする
wait_for_pod_deleted() {
  local timeout_sec="$1"
  local elapsed=0
  local interval=2

  while [ "$elapsed" -lt "$timeout_sec" ]; do
    if ! kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" 2>/dev/null >/dev/null; then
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
trap 'stop_kanata; cleanup_pod' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m2 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "SHIM_BIN=$SHIM_BIN"
log "KERNEL_PATH=$KERNEL_PATH"
log "ARTIFACTS_DIR=$ARTIFACTS_DIR"
log "RUN_DIR=$RUN_DIR"
log "POD_SUBNET=$POD_SUBNET"
log "KUBE_CONTEXT=$KUBE_CONTEXT"
log "POD_TIMEOUT=${POD_TIMEOUT}s"

[ -f "$KANATA_BIN" ] || {
  echo "ERROR: kanata バイナリが見つかりません: $KANATA_BIN"
  echo "  -> make build を先に実行してください"
  exit 1
}

[ -f "$SHIM_BIN" ] || {
  echo "ERROR: kanata-pod-shim バイナリが見つかりません: $SHIM_BIN"
  echo "  -> make build を先に実行してください"
  exit 1
}

[ -f "$KERNEL_PATH" ] || {
  echo "ERROR: カーネルイメージが見つかりません: $KERNEL_PATH"
  echo "  -> make fetch-kernel を先に実行してください"
  exit 1
}

kubectl_e2e cluster-info --request-timeout=5s > /dev/null 2>&1 || {
  echo "ERROR: kind クラスタ $KUBE_CONTEXT に接続できません"
  echo "  -> make kind-up を先に実行してください"
  exit 1
}

# kanata-netd が起動中か確認
if ! launchctl list "$NETD_SERVICE" >/dev/null 2>&1 && \
   ! pgrep -x kanata-netd >/dev/null 2>&1; then
  echo "ERROR: kanata-netd ($NETD_SERVICE) が起動していません"
  echo "  -> make netd-install を実行後、launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/io.kanata.netd.plist"
  echo "  -> または手動で sudo kanata-netd を起動してください"
  exit 1
fi
log "kanata-netd: 起動中"

# run-dir を作成
mkdir -p "$RUN_DIR"

# ログファイルを初期化
rm -f "$LOG_FILE"
touch "$LOG_FILE"

# ---------------------------------------------------------------------------
# T0: クリーンアップ
# ---------------------------------------------------------------------------
log "T0: クリーンアップ"
stop_kanata
cleanup_orphan_shims
cleanup_pod
cleanup_node
pass "T0: クリーンアップ完了"

# ---------------------------------------------------------------------------
# T1: kanata 起動 → Node Ready
# ---------------------------------------------------------------------------
log "T1: kanata 起動 → Node Ready 待ち (timeout=${READY_TIMEOUT}s)"
start_kanata

ready_elapsed=0
if ! ready_elapsed=$(wait_for_ready_status "True" "$READY_TIMEOUT"); then
  fail "T1: Node が ${READY_TIMEOUT}s 以内に Ready にならなかった"
fi
pass "T1: Node Ready — ${ready_elapsed}s で到達"

# ---------------------------------------------------------------------------
# T2: nginx Pod を apply
# ---------------------------------------------------------------------------
log "T2: nginx Pod を apply (image=$TEST_IMAGE)"

kubectl_e2e apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${TEST_POD_NAME}
  namespace: ${TEST_POD_NS}
  labels:
    app: e2e-m2-nginx
spec:
  tolerations:
    - key: virtual-kubelet.io/provider
      effect: NoSchedule
      operator: Exists
  nodeSelector:
    type: virtual-kubelet
  containers:
    - name: nginx
      image: ${TEST_IMAGE}
      ports:
        - containerPort: 80
      resources:
        requests:
          cpu: "100m"
          memory: "64Mi"
        limits:
          cpu: "500m"
          memory: "128Mi"
EOF

pass "T2: Pod apply 完了"

# ---------------------------------------------------------------------------
# T3: Pod Running + Pod IP (初回 pull 込みで POD_TIMEOUT s)
# ---------------------------------------------------------------------------
log "T3: Pod Running 待ち (timeout=${POD_TIMEOUT}s; 初回 pull + ext4 変換込み)"

pod_elapsed=0
wait_result=0
pod_elapsed=$(wait_for_pod_phase "Running" "$POD_TIMEOUT") || wait_result=$?

if [ "$wait_result" -eq 2 ]; then
  fail "T3: Pod が Failed になった (elapsed=${pod_elapsed}s)"
elif [ "$wait_result" -ne 0 ]; then
  fail "T3: Pod が ${POD_TIMEOUT}s 以内に Running にならなかった"
fi
pass "T3: Pod Running — ${pod_elapsed}s で到達"

# Pod IP を取得
POD_IP=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
[ -n "$POD_IP" ] || fail "T3: Pod IP が空"
pass "T3: Pod IP = $POD_IP"

# kubectl get pod -o wide で Pod IP が表示されることを確認
WIDE_OUTPUT=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" -o wide 2>/dev/null)
echo "$WIDE_OUTPUT" | grep -q "$POD_IP" \
  || fail "T3: kubectl get pod -o wide に Pod IP が見つからない (got: $WIDE_OUTPUT)"
pass "T3: kubectl get pod -o wide → Pod IP 表示確認"

# Pod UID と restartCount を記録 (T5 で比較)
POD_UID=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
RESTART_COUNT_BEFORE=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
log "  Pod UID=$POD_UID, restartCount=$RESTART_COUNT_BEFORE"

# shim PID を記録 (T6 の shim 消滅チェックで使う)
SHIM_PID=""
if [ -n "$POD_UID" ]; then
  SHIM_PID_FILE="$RUN_DIR/$POD_UID.pid"
  if [ -f "$SHIM_PID_FILE" ]; then
    SHIM_PID=$(cat "$SHIM_PID_FILE" 2>/dev/null || echo "")
    log "  shim PID=$SHIM_PID (from $SHIM_PID_FILE)"
  else
    log "  WARNING: shim PID ファイルが見つからない: $SHIM_PID_FILE"
  fi
fi

# ---------------------------------------------------------------------------
# T4: Mac から Pod IP に curl → nginx 応答
# ---------------------------------------------------------------------------
log "T4: curl http://$POD_IP → nginx 応答確認"

CURL_RESPONSE=""
CURL_OK=false
for attempt in 1 2 3; do
  CURL_RESPONSE=$(curl --silent --max-time 10 "http://${POD_IP}" 2>/dev/null || echo "")
  if echo "$CURL_RESPONSE" | grep -qi "nginx\|Welcome\|html"; then
    CURL_OK=true
    break
  fi
  log "  curl attempt $attempt 失敗、3s 後リトライ"
  sleep 3
done
$CURL_OK || fail "T4: curl http://$POD_IP — nginx 応答なし (got: '${CURL_RESPONSE:0:200}')"
pass "T4: curl http://$POD_IP → nginx 応答 OK"

# ---------------------------------------------------------------------------
# T5: kanata kill -9 → 再起動 → Pod Running のまま
# ---------------------------------------------------------------------------
log "T5: kanata kill -9 (PID=$KANATA_PID)"
kill -9 "$KANATA_PID" 2>/dev/null || fail "T5: kill -9 失敗 (PID=$KANATA_PID)"
KANATA_PID=""

# kill 後に shim プロセスが残っていることを確認
sleep 2
if pgrep -x kanata-pod-shim >/dev/null 2>&1; then
  pass "T5: kanata kill -9 後も shim プロセスが生存"
else
  log "  WARNING: shim プロセスが見つからない — VM が PodRuntime プロセス外で動いているか確認"
fi

log "T5: kanata 再起動"
start_kanata

ready_restart_elapsed=0
if ! ready_restart_elapsed=$(wait_for_ready_status "True" "$READY_TIMEOUT"); then
  fail "T5: 再起動後 Node が ${READY_TIMEOUT}s 以内に Ready に戻らなかった"
fi
pass "T5: Node Ready 復帰 — ${ready_restart_elapsed}s で到達"

# Pod Running 継続を assert (最大 30s 待機: PodController が状態復元するまで)
log "T5: Pod 状態復元確認 (最大 30s)"
pod_restored_elapsed=0
pod_phase_after="Unknown"
for _ in $(seq 1 10); do
  pod_phase_after=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  [ "$pod_phase_after" = "Running" ] && break
  sleep 3
  pod_restored_elapsed=$((pod_restored_elapsed + 3))
done
[ "$pod_phase_after" = "Running" ] \
  || fail "T5: Pod phase = '$pod_phase_after' (want: Running, 30s 待機済み)"
pass "T5: Pod phase = Running (${pod_restored_elapsed}s で復元)"

POD_IP_AFTER=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
[ "$POD_IP_AFTER" = "$POD_IP" ] \
  || fail "T5: Pod IP が変化した (before=$POD_IP, after=$POD_IP_AFTER)"
pass "T5: Pod IP 不変 ($POD_IP)"

RESTART_COUNT_AFTER=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
[ "$RESTART_COUNT_AFTER" = "$RESTART_COUNT_BEFORE" ] \
  || fail "T5: restartCount が変化した (before=$RESTART_COUNT_BEFORE, after=$RESTART_COUNT_AFTER)"
pass "T5: restartCount 不変 ($RESTART_COUNT_BEFORE)"

# curl が通ることも確認
CURL_RESPONSE_AFTER=""
CURL_OK_AFTER=false
for attempt in 1 2 3; do
  CURL_RESPONSE_AFTER=$(curl --silent --max-time 10 "http://${POD_IP_AFTER}" 2>/dev/null || echo "")
  if echo "$CURL_RESPONSE_AFTER" | grep -qi "nginx\|Welcome\|html"; then
    CURL_OK_AFTER=true
    break
  fi
  sleep 3
done
$CURL_OK_AFTER || fail "T5: 再起動後 curl http://$POD_IP_AFTER — nginx 応答なし"
pass "T5: 再起動後 curl → nginx 応答 OK"

# ---------------------------------------------------------------------------
# T6: kubectl delete pod → 削除完了 + shim 消滅
# ---------------------------------------------------------------------------
log "T6: kubectl delete pod (grace=30)"
kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_POD_NS" --grace-period=30 &
DELETE_PID=$!

delete_elapsed=0
delete_result=0
delete_elapsed=$(wait_for_pod_deleted "$DELETE_TIMEOUT") || delete_result=$?
if [ "$delete_result" -ne 0 ]; then
  kill "$DELETE_PID" 2>/dev/null || true
  fail "T6: Pod が ${DELETE_TIMEOUT}s 以内に削除されなかった"
fi
wait "$DELETE_PID" 2>/dev/null || true
pass "T6: Pod 削除完了 — ${delete_elapsed}s で到達"

# shim プロセスが消えたことを確認 (最大 15s 待機)
# SHIM_PID が記録されている場合はそのプロセスだけを確認する。
# 古い e2e 実行で残った孤児 shim (T0 で kill 済みのはず) の影響を受けないようにする。
shim_gone=false
if [ -n "$SHIM_PID" ]; then
  # PID ベースで確認: kill -0 でプロセス存在チェック
  for _ in $(seq 1 15); do
    if ! kill -0 "$SHIM_PID" 2>/dev/null; then
      shim_gone=true
      break
    fi
    sleep 1
  done
  if ! $shim_gone; then
    echo "  FAIL: shim PID=$SHIM_PID が Pod 削除後も残っている"
    echo "--- shim プロセス ---"
    pgrep -la kanata-pod-shim 2>/dev/null || echo "(なし)"
    echo "--- run-dir 内容 ---"
    ls -la "$RUN_DIR" 2>/dev/null || echo "($RUN_DIR なし)"
    fail "T6: shim プロセスが Pod 削除後も残っている"
  fi
else
  # SHIM_PID 未記録: システム全体から pgrep で確認 (孤児がいない前提)
  for _ in $(seq 1 15); do
    if ! pgrep -x kanata-pod-shim >/dev/null 2>&1; then
      shim_gone=true
      break
    fi
    sleep 1
  done
  $shim_gone || fail "T6: shim プロセスが Pod 削除後も残っている"
fi
pass "T6: shim プロセス消滅"

# run dir が消えたことを確認
RUN_DIR_POD="$RUN_DIR/$POD_UID"
if [ -d "$RUN_DIR_POD" ]; then
  log "  WARNING: run dir $RUN_DIR_POD が残っている — PodRuntime.cleanup を確認"
else
  pass "T6: run dir クリーンアップ完了 ($RUN_DIR_POD)"
fi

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
echo "=== e2e-m2 全テスト PASS ==="
echo "  T1 Node Ready:         ${ready_elapsed}s"
echo "  T3 Pod Running:        ${pod_elapsed}s"
echo "  T3 Pod IP:             $POD_IP"
echo "  T4 curl nginx:         PASS"
echo "  T5 kanata 再起動:      ${ready_restart_elapsed}s"
echo "  T5 Pod 状態復元:       ${pod_restored_elapsed}s"
echo "  T5 podIP 不変:         $POD_IP"
echo "  T5 restartCount 不変:  $RESTART_COUNT_BEFORE"
echo "  T6 Pod 削除:           ${delete_elapsed}s"
echo "  T6 shim 消滅:          PASS"
echo ""

E2E_EXIT=0
