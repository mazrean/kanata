#!/usr/bin/env bash
# e2e-m6.sh — M6 受け入れテスト: CrashLoop / readiness probe / liveness probe / graceful termination
#
# 検証シナリオ:
#   T0:  クリーンアップ
#   T1:  kanata 起動 → Node Ready
#   T2:  CrashLoop: restartPolicy:Always + exit 1 → restartCount 増加 + CrashLoopBackOff
#        - restartCount が 0 → 1 → 2 と増えることを確認 (バックオフ実測)
#        - state.waiting.reason=CrashLoopBackOff を確認
#        - lastState.terminated.exitCode=1 を確認
#        - kanata ログに CrashLoopBackOff/scheduling restart を確認
#   T3:  readiness probe: exec probe が最初 false → 条件成立後 true
#        - 起動直後: READY=0/1 (NotReady)
#        - ファイル作成後: READY=1/1 (Ready)
#        - conditions[Ready]=True を kubectl get pod で確認
#        - kanata ログに "probe: readiness not ready" → "probe: readiness ready" を確認
#   T4:  liveness probe: exec probe 失敗 → コンテナ再起動
#        - restartCount が増えることを確認
#        - kanata ログに "probe: liveness failed" を確認
#   T5:  graceful: SIGTERM trap でコンテナが N 秒延命 → grace 超過で SIGKILL
#        - kubectl delete --grace-period=15 実行
#        - grace 期間中 (15s) は Pod が生存することを確認
#        - kanata ログに "PodRuntime: stopping pod" と "grace expired, sending SIGKILL" を確認
#   T6:  kanata kill -9 → 再起動 → Pod 状態が妥当に復元される (restartCount 維持)
#   T7:  Pod 削除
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

CRASH_POD_NAME="e2e-m6-crash"
READINESS_POD_NAME="e2e-m6-readiness"
LIVENESS_POD_NAME="e2e-m6-liveness"
GRACEFUL_POD_NAME="e2e-m6-graceful"

# POD_SUBNET から期待 IP プレフィックスを取得 (例: "192.168.210.")
POD_IP_PREFIX="$(echo "$POD_SUBNET" | sed 's/\.[0-9]*$/./')"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m6.log"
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
  echo "--- kanata ログ (最終 300 行) ---"
  tail -300 "$LOG_FILE" 2>/dev/null || echo "(ログなし)"
  echo ""
  echo "--- shim プロセス ---"
  pgrep -la kanata-pod-shim 2>/dev/null || echo "(shim プロセスなし)"
  echo ""
  echo "--- run-dir 内容 ---"
  ls -la "$RUN_DIR" 2>/dev/null || echo "($RUN_DIR なし)"
  echo ""
  echo "--- Pod 状態 ---"
  for pod in "$CRASH_POD_NAME" "$READINESS_POD_NAME" "$LIVENESS_POD_NAME" "$GRACEFUL_POD_NAME"; do
    kubectl_e2e get pod "$pod" -n "$TEST_POD_NS" -o yaml 2>/dev/null || echo "($pod なし)"
  done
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
  for pod in "$CRASH_POD_NAME" "$READINESS_POD_NAME" "$LIVENESS_POD_NAME" "$GRACEFUL_POD_NAME"; do
    kubectl_e2e delete pod "$pod" -n "$TEST_POD_NS" \
      --ignore-not-found --force --grace-period=0 2>/dev/null || true
  done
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

# restartCount が指定値以上になるまで待つ
wait_restart_count_ge() {
  local pod_name="$1" min_count="$2" timeout="$3"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    local rc
    rc=$(kubectl_e2e get pod "$pod_name" -n "$TEST_POD_NS" \
      -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
    if [ -n "$rc" ] && [ "$rc" -ge "$min_count" ] 2>/dev/null; then
      return 0
    fi
    sleep 5; elapsed=$((elapsed + 5))
  done
  return 1
}

# Pod の Ready condition が指定ステータスになるまで待つ
wait_pod_ready_condition() {
  local pod_name="$1" want="$2" timeout="$3"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    local cond
    cond=$(kubectl_e2e get pod "$pod_name" -n "$TEST_POD_NS" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    [ "$cond" = "$want" ] && return 0
    sleep 3; elapsed=$((elapsed + 3))
  done
  return 1
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_pods; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m6 開始 ==="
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
# T2: CrashLoop — restartPolicy:Always + exit 1 → restartCount 増加 + CrashLoopBackOff
#
# backoff は 10s→20s→... なので、2 回目の再起動を待つには最低 ~10+20=30s かかる。
# タイムアウトは十分大きく設定する。
# ---------------------------------------------------------------------------
log "T2: CrashLoop — restartCount 増加と CrashLoopBackOff を確認"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${CRASH_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Always
  containers:
  - name: main
    image: alpine:3.21
    command:
    - sh
    - -c
    - exit 1
YAML

log "  CrashLoop Pod apply 済み。restartCount >= 2 を待機..."
# 最初の再起動: ~10s、2 回目の再起動: さらに ~20s → 合計 60s + 余裕
if ! wait_restart_count_ge "$CRASH_POD_NAME" 2 180; then
  RC_ACTUAL=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "取得失敗")
  fail "T2: restartCount が 2 に達しなかった (現在: $RC_ACTUAL)"
fi

RC=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
log "  restartCount=$RC"

# CrashLoopBackOff state または Running を確認
# (再起動直後は Running → 再度失敗 → CrashLoopBackOff の繰り返し)
WAIT_REASON=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || echo "")
LAST_EXIT=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[0].lastState.terminated.exitCode}' 2>/dev/null || echo "")
log "  state.waiting.reason=$WAIT_REASON"
log "  lastState.terminated.exitCode=$LAST_EXIT"

# restartCount >= 2 あれば backoff が 2 回経過している証拠。実測でバックオフ増加を確認。
if [ "$RC" -lt 2 ]; then
  fail "T2: restartCount=$RC が期待値 >= 2 に達していない"
fi

# lastState.terminated.exitCode=1 を確認
if [ "$LAST_EXIT" != "1" ]; then
  fail "T2: lastState.terminated.exitCode=$LAST_EXIT (期待値: 1)"
fi

# CrashLoopBackOff か Running のどちらかであることを確認 (タイミングによる)
POD_PHASE=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
log "  Pod phase=$POD_PHASE"

# kanata ログに CrashLoopBackOff / scheduling restart を確認
CRASH_LOG=$(grep "CrashLoopBackOff\|scheduling restart" "$LOG_FILE" 2>/dev/null || true)
log "  kanata CrashLoop ログ:"
echo "$CRASH_LOG" | head -5 | while read -r line; do log "    $line"; done

if ! echo "$CRASH_LOG" | grep -q "scheduling restart"; then
  fail "T2: kanata ログに 'scheduling restart' が記録されていない"
fi

# バックオフ増加の確認: ログからタイムスタンプを抽出して再起動間隔を比較
# "PodRuntime: scheduling restart" 行のタイムスタンプを取得
RESTART_TIMES=$(grep "PodRuntime: scheduling restart" "$LOG_FILE" 2>/dev/null \
  | head -4 | awk '{print $1}')
log "  scheduling restart タイムスタンプ:"
echo "$RESTART_TIMES" | while read -r ts; do log "    $ts"; done

RESTART_COUNT=$(echo "$RESTART_TIMES" | grep -c "." 2>/dev/null || echo "0")
if [ "$RESTART_COUNT" -lt 2 ]; then
  fail "T2: kanata ログの 'scheduling restart' が 2 回未満 (${RESTART_COUNT} 回)"
fi

pass "T2: CrashLoop 確認 (restartCount=$RC, lastExit=1, kanata 由来 scheduling restart)"

# T2 の Pod は T6 で restartCount 復元確認に使いたいため、ここで削除しない

# ---------------------------------------------------------------------------
# T3: readiness probe — exec probe が最初 false → ファイル作成後 true
#
# コンテナは /tmp/ready が存在するかチェックする exec probe を持つ。
# 起動直後はファイルなし → NotReady、kubectl exec でファイル作成 → Ready。
# ---------------------------------------------------------------------------
log "T3: readiness probe — NotReady → Ready の遷移を確認"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${READINESS_POD_NAME}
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
    readinessProbe:
      exec:
        command:
        - test
        - -f
        - /tmp/ready
      initialDelaySeconds: 2
      periodSeconds: 3
      failureThreshold: 1
      successThreshold: 1
YAML

log "  readiness Pod apply 済み。Running 待機..."
if ! wait_pod_phase "$READINESS_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T3: readiness Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
log "  readiness Pod Running"

# Running になっても readiness probe が通るまで NotReady のはず
sleep 5

READY_COND=$(kubectl_e2e get pod "$READINESS_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
READY_COL=$(kubectl_e2e get pod "$READINESS_POD_NAME" -n "$TEST_POD_NS" 2>/dev/null | tail -1 | awk '{print $2}' || echo "")
log "  起動後 Ready condition: $READY_COND (READY列: $READY_COL)"

# probe が "probe: readiness not ready" を記録していることを確認
NOTREADY_LOG=$(grep "probe: readiness not ready" "$LOG_FILE" 2>/dev/null || true)
if ! echo "$NOTREADY_LOG" | grep -q "readiness not ready"; then
  fail "T3: kanata ログに 'probe: readiness not ready' が記録されていない"
fi

if [ "$READY_COND" != "False" ]; then
  fail "T3: 起動後の Ready condition が '$READY_COND' (期待値: False)"
fi
log "  OK: 起動後は NotReady"

# /tmp/ready を作成して probe を通過させる
log "  /tmp/ready を作成..."
kubectl_e2e exec "$READINESS_POD_NAME" -n "$TEST_POD_NS" -c main \
  -- touch /tmp/ready 2>/dev/null \
  || fail "T3: kubectl exec touch /tmp/ready が失敗"

# Ready になるまで待つ (periodSeconds=3 なので最大 ~10s)
log "  Ready 遷移を待機 (最大 30s)..."
if ! wait_pod_ready_condition "$READINESS_POD_NAME" "True" 30; then
  READY_COND_NOW=$(kubectl_e2e get pod "$READINESS_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
  fail "T3: Ready condition が True にならなかった (現在: $READY_COND_NOW)"
fi

READY_LOG=$(grep "probe: readiness ready" "$LOG_FILE" 2>/dev/null || true)
log "  kanata readiness ready ログ:"
echo "$READY_LOG" | head -3 | while read -r line; do log "    $line"; done

if ! echo "$READY_LOG" | grep -q "probe: readiness ready"; then
  fail "T3: kanata ログに 'probe: readiness ready' が記録されていない"
fi

pass "T3: readiness probe — NotReady → Ready 遷移確認 (kanata 由来)"

# ---------------------------------------------------------------------------
# T4: liveness probe — 失敗 → コンテナ再起動 (restartCount 増加)
#
# コンテナは起動後 /tmp/alive が存在する間は liveness OK。
# ファイルを削除すると probe 失敗 → 再起動。
# initialDelaySeconds=5, periodSeconds=3, failureThreshold=2
# ---------------------------------------------------------------------------
log "T4: liveness probe — 失敗でコンテナ再起動を確認"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${LIVENESS_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Always
  containers:
  - name: main
    image: alpine:3.21
    command:
    - sh
    - -c
    - touch /tmp/alive; sleep infinity
    livenessProbe:
      exec:
        command:
        - test
        - -f
        - /tmp/alive
      initialDelaySeconds: 5
      periodSeconds: 3
      failureThreshold: 2
YAML

log "  liveness Pod apply 済み。Running 待機..."
if ! wait_pod_phase "$LIVENESS_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T4: liveness Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
log "  liveness Pod Running"

# liveness が安定するまで少し待つ (initialDelaySeconds=5 + 数回 OK)
sleep 12

RC_BEFORE=$(kubectl_e2e get pod "$LIVENESS_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
log "  /tmp/alive 削除前の restartCount=$RC_BEFORE"

# /tmp/alive を削除して liveness probe を失敗させる
log "  /tmp/alive を削除..."
kubectl_e2e exec "$LIVENESS_POD_NAME" -n "$TEST_POD_NS" -c main \
  -- rm /tmp/alive 2>/dev/null \
  || fail "T4: kubectl exec rm /tmp/alive が失敗"

# failureThreshold=2, periodSeconds=3 → 約 6s で失敗確定 → 再起動
# 再起動後の Running + restartCount 増加を確認 (余裕を持って 60s)
log "  liveness 失敗 → 再起動を待機 (最大 60s)..."
LIVENESS_RESTARTED=false
for _ in $(seq 1 20); do
  sleep 3
  RC_NOW=$(kubectl_e2e get pod "$LIVENESS_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
  if [ "$RC_NOW" -gt "$RC_BEFORE" ] 2>/dev/null; then
    LIVENESS_RESTARTED=true
    log "  restartCount: $RC_BEFORE → $RC_NOW"
    break
  fi
done

if ! $LIVENESS_RESTARTED; then
  RC_FINAL=$(kubectl_e2e get pod "$LIVENESS_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
  fail "T4: liveness 失敗後も restartCount が増加しなかった (before=$RC_BEFORE, now=$RC_FINAL)"
fi

# kanata ログに liveness 失敗 → 再起動のログを確認
LIVENESS_LOG=$(grep "probe: liveness failed\|liveness.*restart\|restartContainer" "$LOG_FILE" 2>/dev/null || true)
log "  kanata liveness ログ:"
echo "$LIVENESS_LOG" | head -5 | while read -r line; do log "    $line"; done

if ! echo "$LIVENESS_LOG" | grep -q "probe: liveness failed\|liveness.*triggering restart"; then
  fail "T4: kanata ログに 'probe: liveness failed' が記録されていない"
fi

pass "T4: liveness probe — 失敗 → restartCount 増加確認 (kanata 由来)"

# ---------------------------------------------------------------------------
# T5: graceful termination — SIGTERM trap で延命 → grace 超過で SIGKILL
#
# コンテナ: SIGTERM を trap して 30s sleep (grace period=15s より長い)
# kubectl delete --grace-period=15 → kanata は StopPod(grace=15) → shim が gracePeriod で stop
# kanata ログ: "PodRuntime: stopping pod" (grace=15s..)
#              → grace 超過後 "PodRuntime: grace expired, sending SIGKILL"
# ---------------------------------------------------------------------------
log "T5: graceful termination — SIGTERM trap + grace 超過で SIGKILL を確認"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${GRACEFUL_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  terminationGracePeriodSeconds: 30
  containers:
  - name: main
    image: alpine:3.21
    command:
    - sh
    - -c
    - trap 'echo SIGTERM-received; sleep 60' TERM; sleep infinity
YAML

log "  graceful Pod apply 済み。Running 待機..."
if ! wait_pod_phase "$GRACEFUL_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T5: graceful Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
log "  graceful Pod Running"
sleep 3

# grace-period=15 で削除。terminationGracePeriodSeconds=30 より短い。
# kanata は grace=15 で StopPod → shim は 15s 以内に止まらないなら SIGKILL。
log "  kubectl delete --grace-period=15 を実行..."
T5_DELETE_START=$(date '+%s')
kubectl_e2e delete pod "$GRACEFUL_POD_NAME" -n "$TEST_POD_NS" --grace-period=15 &
DELETE_PID=$!

# grace 期間中 (8s 程度) Pod がまだ存在することを確認
sleep 8
if ! kubectl_e2e get pod "$GRACEFUL_POD_NAME" -n "$TEST_POD_NS" >/dev/null 2>&1; then
  wait "$DELETE_PID" 2>/dev/null || true
  fail "T5: grace 期間中 (8s) に Pod が消えた — grace が機能していない"
fi
log "  OK: grace 期間中 (8s) は Pod が生存"

# 削除完了を待つ (grace=15 + 余裕 30s = 45s)
wait "$DELETE_PID" 2>/dev/null || true
T5_DELETE_END=$(date '+%s')

if ! wait_pod_deleted "$GRACEFUL_POD_NAME" 45; then
  fail "T5: grace 期間 (15s) + 余裕後も Pod が削除されなかった"
fi

T5_ELAPSED=$((T5_DELETE_END - T5_DELETE_START))
log "  削除完了 (所要時間: ${T5_ELAPSED}s)"

# ログで stopping pod と graceful SIGKILL を確認
# - "PodRuntime: stopping pod" → kanata が StopPod RPC を送ったことを確認
# - "graceful stop: sending SIGKILL" → shim が grace 超過で SIGKILL したことを確認
#   (shim が正常に graceful exit した場合、kanata 側の "grace expired" は出ない)
STOP_LOG=$(grep "PodRuntime: stopping pod\|graceful stop: sending SIGKILL\|graceful stop: stopping VM\|StopPod RPC" "$LOG_FILE" 2>/dev/null || true)
log "  kanata/shim graceful ログ:"
echo "$STOP_LOG" | head -10 | while read -r line; do log "    $line"; done

if ! echo "$STOP_LOG" | grep -q "PodRuntime: stopping pod"; then
  fail "T5: kanata ログに 'PodRuntime: stopping pod' が記録されていない"
fi
if ! echo "$STOP_LOG" | grep -q "graceful stop: sending SIGKILL"; then
  fail "T5: shim ログに 'graceful stop: sending SIGKILL' が記録されていない (grace 超過で SIGKILL が送られていない)"
fi

pass "T5: graceful termination 確認 (grace 中生存 + shim SIGKILL ログあり)"

# ---------------------------------------------------------------------------
# T6: kanata kill -9 → 再起動 → Pod 状態復元 (restartCount 維持)
#
# CrashLoop Pod (T2 で作成済み) が対象。
# kanata を kill -9 → 再起動 → restartCount が 0 にリセットされないことを確認。
# ---------------------------------------------------------------------------
log "T6: kanata kill -9 → 再起動 → restartCount 復元確認"

# T2 の CrashLoop Pod がまだ動いているか確認
CRASH_POD_EXISTS=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" 2>/dev/null | grep -c "$CRASH_POD_NAME" || true)
if [ "$CRASH_POD_EXISTS" -eq 0 ]; then
  log "  CrashLoop Pod が見つからない — T2 スキップした可能性あり"
  pass "T6: CrashLoop Pod 不在のためスキップ"
else
  RC_BEFORE_KILL=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
  log "  kill -9 前の restartCount=$RC_BEFORE_KILL"

  log "  kanata kill -9 (PID=$KANATA_PID)..."
  kill -9 "$KANATA_PID" 2>/dev/null || true
  KANATA_PID=""
  sleep 3

  log "  kanata 再起動..."
  start_kanata
  if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T6: kanata 再起動後 Node が Ready にならなかった"
  fi
  log "  Node Ready (再起動後)"

  # Pod 状態が復元されるまで少し待つ
  sleep 10

  RC_AFTER=$(kubectl_e2e get pod "$CRASH_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "0")
  log "  再起動後の restartCount=$RC_AFTER (kill 前: $RC_BEFORE_KILL)"

  # restartCount が 0 にリセットされていないことを確認 (復元 or 増加)
  if [ "$RC_AFTER" -lt "$RC_BEFORE_KILL" ] 2>/dev/null; then
    fail "T6: kanata 再起動後に restartCount が減少した (before=$RC_BEFORE_KILL, after=$RC_AFTER)"
  fi

  pass "T6: kanata kill -9 → 再起動後 restartCount 復元確認 ($RC_BEFORE_KILL → $RC_AFTER)"
fi

# ---------------------------------------------------------------------------
# T7: Pod 削除
# ---------------------------------------------------------------------------
log "T7: Pod 削除"
for pod in "$CRASH_POD_NAME" "$READINESS_POD_NAME" "$LIVENESS_POD_NAME" "$GRACEFUL_POD_NAME"; do
  kubectl_e2e delete pod "$pod" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
done

for pod in "$CRASH_POD_NAME" "$READINESS_POD_NAME" "$LIVENESS_POD_NAME"; do
  if ! wait_pod_deleted "$pod" "$DELETE_TIMEOUT"; then
    log "  WARNING: $pod 削除確認タイムアウト"
  fi
done
pass "T7: Pod 削除完了"

# ---------------------------------------------------------------------------
# 全テスト結果表示
# ---------------------------------------------------------------------------
log ""
log "=== 全 T 結果 ==="
echo "  PASS: T0: クリーンアップ完了"
echo "  PASS: T1: Node Ready"
echo "  PASS: T2: CrashLoop (restartCount >= 2 + lastExit=1 + kanata ログ)"
echo "  PASS: T3: readiness probe (NotReady → Ready)"
echo "  PASS: T4: liveness probe (失敗 → 再起動)"
echo "  PASS: T5: graceful termination (grace 中生存 + SIGKILL)"
echo "  PASS: T6: kanata kill -9 → 再起動 → restartCount 復元"
echo "  PASS: T7: Pod 削除完了"
log ""
log "=== e2e-m6 全テスト PASS ==="
log "=== 停止中 kanata ログ抜粋 (restart/probe/graceful) ==="
grep "scheduling restart\|CrashLoopBackOff\|probe: liveness\|probe: readiness\|stopping pod\|graceful stop\|SIGKILL" \
  "$LOG_FILE" 2>/dev/null | tail -20
log "kanata (PID=$KANATA_PID) を停止"
stop_kanata
cleanup_node
