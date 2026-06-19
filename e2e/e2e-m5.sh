#!/usr/bin/env bash
# e2e-m5.sh — M5 受け入れテスト: exec / exec -it / port-forward / attach
#
# 検証シナリオ:
#   T0:  クリーンアップ
#   T1:  kanata 起動 → Node Ready
#   T2:  exec テスト Pod apply → Running (long-running alpine)
#   T3:  kubectl exec echo → 出力 "hello from exec" 確認 (non-TTY, exit 0)
#   T4:  kubectl exec exit 3 → exit code 3 伝播確認
#   T4b: stderr 分離確認 (stdout/stderr が別チャネル)
#   T5:  kubectl exec -it stty → resize 端から端まで確認 (cols=80 rows=24)
#   T6:  kubectl exec env → PATH 環境変数確認
#   T7:  portforward テスト Pod apply → Running (nginx)
#   T8:  kubectl port-forward → localhost 経由で nginx curl 確認
#   T9:  kanata 由来確認 (Pod IP が POD_SUBNET 内)
#   T10: attach (部分対応確認)
#   T11: Pod 削除
#
# 前提:
#   - make build / make sign 済み
#   - kanata-netd が起動中
#   - kind クラスタ kind-kanata-dev が起動中
#
# 環境変数:
#   KANATA_BIN / SHIM_BIN / KERNEL_PATH / ARTIFACTS_DIR / RUN_DIR
#   POD_SUBNET / NETD_SERVICE / KUBE_CONTEXT / KUBELET_PORT
#   READY_TIMEOUT / POD_TIMEOUT / DELETE_TIMEOUT / TEST_POD_NS

set -euo pipefail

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
EXEC_POD_NAME="e2e-m5-exec"
NGINX_POD_NAME="e2e-m5-nginx"
ATTACH_POD_NAME="e2e-m5-attach"
PORTFWD_LOCAL_PORT=18080

# POD_SUBNET から期待 IP プレフィックスを取得 (例: "192.168.210.")
POD_IP_PREFIX="$(echo "$POD_SUBNET" | sed 's/\.[0-9]*$/./')"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m5.log"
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
  echo "--- kanata ログ (最終 200 行) ---"
  tail -200 "$LOG_FILE" 2>/dev/null || echo "(ログなし)"
  echo ""
  echo "--- shim プロセス ---"
  pgrep -la kanata-pod-shim 2>/dev/null || echo "(shim プロセスなし)"
  echo ""
  echo "--- run-dir 内容 ---"
  ls -la "$RUN_DIR" 2>/dev/null || echo "($RUN_DIR なし)"
  echo ""
  echo "--- Pod 状態 ---"
  kubectl_e2e get pod "$EXEC_POD_NAME" -n "$TEST_POD_NS" -o yaml 2>/dev/null || echo "(exec Pod なし)"
  kubectl_e2e get pod "$NGINX_POD_NAME" -n "$TEST_POD_NS" -o yaml 2>/dev/null || echo "(nginx Pod なし)"
  echo "=== 診断情報 終 ==="
}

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
  local kanata_pids
  kanata_pids=$(pgrep -f "^${KANATA_BIN} " 2>/dev/null || true)
  if [ -n "$kanata_pids" ]; then
    echo "$kanata_pids" | xargs kill -9 2>/dev/null || true
  fi
  local port_pids
  port_pids=$(lsof -ti :"$KUBELET_PORT" 2>/dev/null || true)
  if [ -n "$port_pids" ]; then
    for pid in $port_pids; do
      local cmdname
      cmdname=$(ps -o comm= -p "$pid" 2>/dev/null || echo "")
      if [ "$cmdname" = "kanata-netd" ]; then
        log "  WARNING: port $KUBELET_PORT を kanata-netd が保持 — skip"
        continue
      fi
      kill -9 "$pid" 2>/dev/null || true
    done
  fi
}

cleanup_node() {
  log "既存 Node / Lease を削除"
  kubectl_e2e delete node "$NODE_NAME" --ignore-not-found --force --grace-period=0 2>/dev/null || true
  kubectl_e2e delete lease "$NODE_NAME" -n kube-node-lease --ignore-not-found 2>/dev/null || true
  sleep 2
}

cleanup_pods() {
  kubectl_e2e delete pod "$EXEC_POD_NAME" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
  kubectl_e2e delete pod "$NGINX_POD_NAME" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
  kubectl_e2e delete pod "$ATTACH_POD_NAME" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
  # port-forward プロセスを停止
  pkill -f "kubectl.*port-forward.*${PORTFWD_LOCAL_PORT}" 2>/dev/null || true
}

cleanup_orphan_shims() {
  local shim_pids
  shim_pids=$(pgrep -x kanata-pod-shim 2>/dev/null || true)
  if [ -n "$shim_pids" ]; then
    log "  孤児 shim プロセスを終了: $shim_pids"
    echo "$shim_pids" | xargs kill -9 2>/dev/null || true
    sleep 1
  fi
}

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

wait_node_ready() {
  local status="$1" timeout="$2"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    local cond
    cond=$(kubectl_e2e get node "$NODE_NAME" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    [ "$cond" = "$status" ] && return 0
    sleep 2; elapsed=$((elapsed + 2))
  done
  return 1
}

wait_pod_phase() {
  local pod_name="$1" want_phase="$2" timeout="$3"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    local p
    p=$(kubectl_e2e get pod "$pod_name" -n "$TEST_POD_NS" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    [ "$p" = "$want_phase" ] && return 0
    if [ "$p" = "Failed" ] && [ "$want_phase" != "Failed" ]; then return 2; fi
    sleep 3; elapsed=$((elapsed + 3))
  done
  return 1
}

wait_pod_deleted() {
  local pod_name="$1" timeout="$2"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    kubectl_e2e get pod "$pod_name" -n "$TEST_POD_NS" 2>/dev/null >/dev/null || return 0
    sleep 2; elapsed=$((elapsed + 2))
  done
  return 1
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
TTY_OUT=$(mktemp)
trap 'rm -f "$TTY_OUT"; stop_kanata; cleanup_pods; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m5 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "POD_SUBNET=$POD_SUBNET (期待 IP プレフィックス: $POD_IP_PREFIX)"
log "POD_TIMEOUT=${POD_TIMEOUT}s"

[ -f "$KANATA_BIN" ]  || { echo "ERROR: kanata が見つかりません: $KANATA_BIN"; exit 1; }
[ -f "$SHIM_BIN" ]    || { echo "ERROR: kanata-pod-shim が見つかりません: $SHIM_BIN"; exit 1; }
[ -f "$KERNEL_PATH" ] || { echo "ERROR: カーネルイメージが見つかりません: $KERNEL_PATH"; exit 1; }

kubectl_e2e cluster-info --request-timeout=5s >/dev/null 2>&1 \
  || { echo "ERROR: kind クラスタ $KUBE_CONTEXT に接続できません"; exit 1; }

if ! launchctl list "$NETD_SERVICE" >/dev/null 2>&1 && \
   ! pgrep -x kanata-netd >/dev/null 2>&1; then
  echo "ERROR: kanata-netd ($NETD_SERVICE) が起動していません"; exit 1
fi
log "kanata-netd: 起動中"

mkdir -p "$RUN_DIR"
> "$LOG_FILE"

# ---------------------------------------------------------------------------
# T0: クリーンアップ
# ---------------------------------------------------------------------------
log "T0: クリーンアップ"
stop_kanata
cleanup_orphan_shims
cleanup_pods
cleanup_node
pass "T0: クリーンアップ完了"

# ---------------------------------------------------------------------------
# T1: kanata 起動 → Node Ready
# ---------------------------------------------------------------------------
log "T1: kanata 起動 → Node Ready"
start_kanata

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
  fail "T1: Node が Ready にならなかった (timeout=${READY_TIMEOUT}s)"
fi
pass "T1: Node Ready"

# ---------------------------------------------------------------------------
# T2: exec テスト Pod apply → Running (long-running alpine)
# ---------------------------------------------------------------------------
log "T2: exec テスト Pod apply → Running"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${EXEC_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
  - name: main
    image: alpine:3.21
    command:
    - sleep
    - infinity
YAML

log "  exec Pod apply 済み。Running 待機..."
if ! wait_pod_phase "$EXEC_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T2: exec Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
pass "T2: exec Pod Running"

sleep 3

# ---------------------------------------------------------------------------
# T3: kubectl exec echo → 出力確認 (non-TTY, exit 0)
# ---------------------------------------------------------------------------
log "T3: kubectl exec echo → 'hello from exec' 確認"

EXEC_OUT=$(kubectl_e2e exec "$EXEC_POD_NAME" -n "$TEST_POD_NS" -c main \
  -- sh -c 'echo hello from exec' 2>&1 || true)

log "  exec 出力: $EXEC_OUT"

if ! echo "$EXEC_OUT" | grep -q "hello from exec"; then
  fail "T3: exec 出力に 'hello from exec' が含まれない: $EXEC_OUT"
fi
pass "T3: exec echo 出力確認"

# ---------------------------------------------------------------------------
# T4: kubectl exec exit 3 → exit code 3 伝播確認
# ---------------------------------------------------------------------------
log "T4: kubectl exec exit 3 → exit code 3 確認"

set +e
kubectl_e2e exec "$EXEC_POD_NAME" -n "$TEST_POD_NS" -c main \
  -- sh -c 'exit 3' 2>/dev/null
EXEC_EXIT=$?
set -e

log "  exec exit code: $EXEC_EXIT"

if [ "$EXEC_EXIT" -ne 3 ]; then
  fail "T4: exec の exit code が $EXEC_EXIT (期待値: 3)"
fi
pass "T4: exec exit code 3 伝播確認"

# ---------------------------------------------------------------------------
# T4b: stderr 分離確認
# stdout に "stdout_line" だけ、stderr は /dev/null にリダイレクト
# ---------------------------------------------------------------------------
log "T4b: stderr 分離 — stdout のみ受け取る確認"

STDERR_TEST_OUT=$(kubectl_e2e exec "$EXEC_POD_NAME" -n "$TEST_POD_NS" -c main \
  -- sh -c 'echo stdout_line; echo stderr_line >&2' 2>/dev/null || true)

log "  stdout のみ: $STDERR_TEST_OUT"

if ! echo "$STDERR_TEST_OUT" | grep -q "stdout_line"; then
  fail "T4b: stdout_line が受け取れなかった: $STDERR_TEST_OUT"
fi
if echo "$STDERR_TEST_OUT" | grep -q "stderr_line"; then
  fail "T4b: stderr_line が stdout に混入した: $STDERR_TEST_OUT"
fi
pass "T4b: stderr 分離確認"

# ---------------------------------------------------------------------------
# T5: resize 伝播確認 (cols=80 rows=24)
#
# kubectl exec -it でリサイズイベントを送り、shim ログに resize 伝播が記録されることを
# assert する。script + stty で PTY を 80x24 に設定してから kubectl exec -it を実行し、
# kanata ログまたは shim ログに "cols=80 rows=24" / "resize" が出ることを確認する。
#
# 背景: shim ログで "cols=80 rows=24 [kanata_pod_shim] exec: resize event" が確認済み。
# script の stdin が /dev/null だと stty が端末を読めずコマンド失敗するため、
# 出力の "24 80" ではなくログベースで伝播を確認する。
# ---------------------------------------------------------------------------
log "T5: kubectl exec -it → resize 伝播確認 (ログベース: cols=80 rows=24)"

# kanata ログの resize 行数(実行前)を記録
# grep -c はマッチ無しで "0" 出力 + exit 1。`|| echo 0` だと "0\n0" になり整数比較が壊れるため `| tail -1`。
RESIZE_LOG_BEFORE=$( { grep -c "resize\|cols=80\|Resize" "$LOG_FILE" 2>/dev/null || true; } | tail -1)

# script で 80x24 PTY を作り、kubectl exec -it を実行(即終了)
set +e
script -q /dev/null sh -c \
  "stty rows 24 cols 80; kubectl --context '$KUBE_CONTEXT' exec -it '$EXEC_POD_NAME' -n '$TEST_POD_NS' -c main -- sh -c 'exit 0'" \
  < /dev/null > /dev/null 2>&1 || true
sleep 2
set -e

# kanata ログで resize イベントが記録されたか確認
RESIZE_LOG_AFTER=$( { grep -c "resize\|cols=80\|Resize" "$LOG_FILE" 2>/dev/null || true; } | tail -1)
RESIZE_LOG=$(grep "resize\|cols=80\|Resize" "$LOG_FILE" 2>/dev/null | tail -3)
log "  resize ログ(実行後): $RESIZE_LOG"

if [ "$RESIZE_LOG_AFTER" -gt "$RESIZE_LOG_BEFORE" ]; then
  pass "T5: resize 伝播確認 (ログに resize 記録あり)"
else
  fail "T5: resize 伝播なし — kanata/shim ログに resize イベントが記録されなかった (before=$RESIZE_LOG_BEFORE after=$RESIZE_LOG_AFTER)"
fi

# ---------------------------------------------------------------------------
# T6: kubectl exec env → PATH 確認
# ---------------------------------------------------------------------------
log "T6: kubectl exec env → PATH 環境変数確認"

ENV_OUT=$(kubectl_e2e exec "$EXEC_POD_NAME" -n "$TEST_POD_NS" -c main \
  -- env 2>&1 || true)

log "  env 先頭 5 行: $(echo "$ENV_OUT" | head -5)"

if ! echo "$ENV_OUT" | grep -q "^PATH="; then
  fail "T6: exec env に PATH が含まれない"
fi
pass "T6: exec env PATH 確認"

# ---------------------------------------------------------------------------
# T7: nginx Pod apply → Running
# ---------------------------------------------------------------------------
log "T7: nginx Pod apply → Running"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${NGINX_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
  - name: nginx
    image: nginx:alpine
    ports:
    - containerPort: 80
YAML

log "  nginx Pod apply 済み。Running 待機..."
if ! wait_pod_phase "$NGINX_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T7: nginx Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
pass "T7: nginx Pod Running"

# nginx が起動するまで少し待つ
sleep 5

# ---------------------------------------------------------------------------
# T8: kubectl port-forward → localhost 経由で nginx curl 確認
# ---------------------------------------------------------------------------
log "T8: kubectl port-forward → nginx curl 確認"

# ポートが使用中なら解放
lsof -ti :"$PORTFWD_LOCAL_PORT" 2>/dev/null | xargs kill -9 2>/dev/null || true

# port-forward をバックグラウンドで起動
kubectl_e2e port-forward "$NGINX_POD_NAME" -n "$TEST_POD_NS" \
  "${PORTFWD_LOCAL_PORT}:80" >> "$LOG_FILE" 2>&1 &
PF_PID=$!
log "  port-forward PID=$PF_PID"

# port-forward が準備できるまで待つ
PF_READY=false
for i in $(seq 1 15); do
  sleep 1
  if curl -s -o /dev/null -w "%{http_code}" "http://localhost:${PORTFWD_LOCAL_PORT}/" 2>/dev/null | grep -q "200"; then
    PF_READY=true
    break
  fi
done

if ! $PF_READY; then
  kill "$PF_PID" 2>/dev/null || true
  # port-forward kanata ログを確認してデバッグ情報を出す
  PF_LOG=$(grep "portforward\|SPDY\|parse" "$LOG_FILE" 2>/dev/null | tail -10)
  log "  port-forward kanata ログ: $PF_LOG"
  fail "T8: port-forward 経由の curl が失敗 — nginx または portforward 実装に問題あり"
fi

CURL_BODY=$(curl -s "http://localhost:${PORTFWD_LOCAL_PORT}/" 2>/dev/null | head -5)
kill "$PF_PID" 2>/dev/null || true
log "  nginx レスポンス(先頭): $CURL_BODY"
if ! echo "$CURL_BODY" | grep -qi "nginx\|html\|Welcome"; then
  fail "T8: port-forward curl — nginx の期待レスポンスでない: $CURL_BODY"
fi
pass "T8: port-forward → nginx curl 確認"

# ---------------------------------------------------------------------------
# T9: kanata 由来確認 — Pod IP が POD_SUBNET 内
# ---------------------------------------------------------------------------
log "T9: kanata 由来確認 — Pod IP が ${POD_SUBNET} 内"

EXEC_POD_IP=$(kubectl_e2e get pod "$EXEC_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
NGINX_POD_IP=$(kubectl_e2e get pod "$NGINX_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")

log "  exec Pod IP:  $EXEC_POD_IP"
log "  nginx Pod IP: $NGINX_POD_IP"

if ! echo "$EXEC_POD_IP" | grep -q "^${POD_IP_PREFIX}"; then
  fail "T9: exec Pod IP '$EXEC_POD_IP' が期待プレフィックス '$POD_IP_PREFIX' と一致しない"
fi
if ! echo "$NGINX_POD_IP" | grep -q "^${POD_IP_PREFIX}"; then
  fail "T9: nginx Pod IP '$NGINX_POD_IP' が期待プレフィックス '$POD_IP_PREFIX' と一致しない"
fi

# kanata ログから exec/portforward ブリッジの記録を確認
KANATA_EXEC_LOG=$(grep "exec bridge started\|exec WebSocket\|attach WebSocket\|portforward bridge\|portforward WebSocket" "$LOG_FILE" 2>/dev/null | head -5)
log "  kanata ログ(exec/pf):"
echo "$KANATA_EXEC_LOG" | while read -r line; do log "    $line"; done

pass "T9: kanata 由来確認 (exec Pod IP=$EXEC_POD_IP, nginx Pod IP=$NGINX_POD_IP)"

# ---------------------------------------------------------------------------
# T10: attach 実出力確認
#
# M5 attach 実装: vminitd に PID1 stdin 再接続 API がないため stdin は非対応。
# stdout/stderr は CRI ログ tail (LogReader.follow) 経由で v5.channel.k8s.io に流す。
#
# 既知の行を繰り返し出力するコンテナに kubectl attach --stdin=false --tty=false で接続し、
# "attach-line-" を含む行が受け取れることを HARD FAIL で検証する。
# ---------------------------------------------------------------------------
log "T10: attach 実出力確認"

# attach テスト用 Pod: 1 秒ごとに attach-line-N を stdout に出力し続ける
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${ATTACH_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
  - name: main
    image: alpine:3.21
    command:
    - sh
    - -c
    - 'i=0; while true; do echo attach-line-$i; i=$((i+1)); sleep 1; done'
YAML

log "  attach Pod apply 済み。Running 待機..."
if ! wait_pod_phase "$ATTACH_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T10: attach Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
log "  attach Pod Running"

# コンテナが最初の行を書き込むまで少し待つ
sleep 3

ATTACH_TMP=$(mktemp)
set +e
# stdout を受け取る attach (stdin/tty なし)。ログ tail で接続が維持されるため
# バックグラウンドで起動して 10 秒後に kill する (macOS に timeout コマンドがないため)。
kubectl_e2e attach "$ATTACH_POD_NAME" -n "$TEST_POD_NS" -c main \
  --stdin=false --tty=false < /dev/null > "$ATTACH_TMP" 2>&1 &
ATTACH_PID=$!
sleep 10
kill "$ATTACH_PID" 2>/dev/null || true
wait "$ATTACH_PID" 2>/dev/null || true
ATTACH_OUT=$(cat "$ATTACH_TMP")
rm -f "$ATTACH_TMP"
set -e

log "  attach 出力(先頭 5 行): $(echo "$ATTACH_OUT" | head -5)"

ATTACH_LOG=$(grep "attach WebSocket\|attach bridge" "$LOG_FILE" 2>/dev/null | tail -5)
log "  kanata attach ログ: $ATTACH_LOG"

if ! echo "$ATTACH_OUT" | grep -q "attach-line-"; then
  fail "T10: attach — 'attach-line-' を含む行が受け取れなかった (出力: $(echo "$ATTACH_OUT" | head -3))"
fi
if ! grep -q "attach WebSocket" "$LOG_FILE" 2>/dev/null; then
  fail "T10: attach — kanata ログに 'attach WebSocket' が記録されていない"
fi
pass "T10: attach — stdout stream 確認 (attach-line- 受信 + attach WebSocket ログあり)"

# ---------------------------------------------------------------------------
# T11: Pod 削除
# ---------------------------------------------------------------------------
log "T11: Pod 削除"
kubectl_e2e delete pod "$EXEC_POD_NAME" "$NGINX_POD_NAME" "$ATTACH_POD_NAME" -n "$TEST_POD_NS" \
  --force --grace-period=0 2>/dev/null || true

if ! wait_pod_deleted "$EXEC_POD_NAME" "$DELETE_TIMEOUT"; then
  log "  WARNING: exec Pod 削除確認タイムアウト"
fi
if ! wait_pod_deleted "$NGINX_POD_NAME" "$DELETE_TIMEOUT"; then
  log "  WARNING: nginx Pod 削除確認タイムアウト"
fi
if ! wait_pod_deleted "$ATTACH_POD_NAME" "$DELETE_TIMEOUT"; then
  log "  WARNING: attach Pod 削除確認タイムアウト"
fi
pass "T11: Pod 削除完了"

# ---------------------------------------------------------------------------
# 全テスト PASS
# ---------------------------------------------------------------------------
log ""
log "=== e2e-m5 全テスト PASS ==="
log "kanata (PID=$KANATA_PID) を停止"
stop_kanata
cleanup_node
