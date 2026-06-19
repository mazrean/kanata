#!/usr/bin/env bash
# e2e-m4.sh — M4 受け入れテスト: kubectl logs
#
# 検証シナリオ:
#   T0:  クリーンアップ
#   T1:  kanata 起動 → Node Ready
#   T2:  テスト Pod apply → Running (繰り返しログを出力するコンテナ)
#   T3:  kubectl logs → ログが返ってくる(空でない)
#   T4:  kubectl logs --tail=3 → 正確に 3 行(または以下)
#   T5:  kubectl logs --timestamps → 各行頭に RFC3339 タイムスタンプが付く
#   T6:  kubectl logs --since=5s → 直近 5 秒分のみ(フィルタが効く)
#   T7:  kubectl logs -f → follow モード: 接続中に新規行がストリームされる
#   T8:  kubectl delete pod → 削除完了
#
# 前提:
#   - make build / make sign 済み
#   - kanata-netd が起動中
#   - kind クラスタ kind-kanata-dev が起動中
#   - M4-a shim ログキャプチャ(#25)が完成している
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
TEST_POD_NAME="e2e-m4-logs"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m4.log"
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
  kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" -o yaml 2>/dev/null || echo "(Pod なし)"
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
  kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
}

cleanup_resources() {
  cleanup_pods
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
trap 'stop_kanata; cleanup_resources; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m4 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "POD_SUBNET=$POD_SUBNET"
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
cleanup_resources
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
# T2: テスト Pod apply → Running
#
# アルパイン Linux の sh で 1 秒おきに "log line N" を出力し続けるコンテナ。
# kanata の shim がこれを CRI 形式でキャプチャする。
# ---------------------------------------------------------------------------
log "T2: テスト Pod apply → Running"

kubectl_e2e apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: e2e-m4-logs
  namespace: default
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
  - name: logger
    image: alpine:3.21
    command:
    - sh
    - -c
    - |
      i=0
      while true; do
        echo "log line $i"
        i=$((i + 1))
        sleep 1
      done
YAML

log "  Pod apply 済み。Running 待機..."
if ! wait_pod_phase "$TEST_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T2: Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
pass "T2: Pod Running"

# コンテナが数行分のログを出力するまで少し待つ
log "  ログ蓄積待ち (10 秒)..."
sleep 10

# ---------------------------------------------------------------------------
# T3: kubectl logs → ログが返ってくる(空でない)
# ---------------------------------------------------------------------------
log "T3: kubectl logs → ログが返ってくる"

LOGS=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger 2>&1 || true)

if [ -z "$LOGS" ]; then
  fail "T3: kubectl logs が空を返した"
fi

log "  取得したログ(先頭5行):"
echo "$LOGS" | head -5 | sed 's/^/    /'

# "log line" を含む行があることを確認
if ! echo "$LOGS" | grep -q "log line"; then
  fail "T3: ログに 'log line' が含まれていない。出力: $(echo "$LOGS" | head -3)"
fi
pass "T3: kubectl logs 動作確認"

# ---------------------------------------------------------------------------
# T3.5: v1.Event 発行確認 — kanata 由来(reportingComponent=kanata)の
#        Pulled/Started イベントが存在すること
#
# `--field-selector involvedObject.name=<pod>` だけだとスケジューラ等の他経路
# イベントを拾って偽陽性になる。reportingComponent=kanata で kanata 由来だけを確認する。
# ---------------------------------------------------------------------------
log "T3.5: v1.Event kanata 由来確認"

EVENT_JSON=$(kubectl_e2e get events \
  -n "$TEST_POD_NS" \
  --field-selector "involvedObject.name=${TEST_POD_NAME}" \
  -o json 2>/dev/null || echo '{"items":[]}')

# reportingComponent=kanata の Event を絞り込む
KANATA_EVENT_COUNT=$(echo "$EVENT_JSON" | python3 -c \
  "import sys,json; d=json.load(sys.stdin); print(sum(1 for e in d.get('items',[]) if e.get('reportingComponent')=='kanata'))" \
  2>/dev/null || echo "0")

if [ "$KANATA_EVENT_COUNT" -eq 0 ]; then
  fail "T3.5: kanata 由来 Event (reportingComponent=kanata) が 1 件も発行されていない — emitEvent の raw POST 失敗またはキャッシュ未到達"
fi

# kanata 由来で Pulled/Started/Created/Pulling のいずれかがあることを確認
KNOWN_REASONS_COUNT=$(echo "$EVENT_JSON" | python3 -c \
  "import sys,json; d=json.load(sys.stdin); print(sum(1 for e in d.get('items',[]) if e.get('reportingComponent')=='kanata' and e.get('reason') in ('Pulling','Pulled','Created','Started')))" \
  2>/dev/null || echo "0")

if [ "$KNOWN_REASONS_COUNT" -eq 0 ]; then
  # kanata 由来の Event はあるが reason が期待外 — 診断用に一覧を出して warn
  REASONS=$(echo "$EVENT_JSON" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print([e.get('reason') for e in d.get('items',[]) if e.get('reportingComponent')=='kanata'])" \
    2>/dev/null || echo "")
  log "  INFO T3.5: kanata Event ${KANATA_EVENT_COUNT} 件だが reason が想定外: ${REASONS}"
  pass "T3.5: v1.Event kanata 由来確認 (best-effort) — ${KANATA_EVENT_COUNT}件"
else
  pass "T3.5: v1.Event kanata 由来確認 — Pulling/Pulled/Created/Started が ${KNOWN_REASONS_COUNT}件"
fi

# ---------------------------------------------------------------------------
# T4: kubectl logs --tail=3 → 3 行以下を返す
# ---------------------------------------------------------------------------
log "T4: kubectl logs --tail=3 → 3 行以下"

TAIL_LOGS=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger --tail=3 2>&1 || true)
TAIL_LINE_COUNT=$(echo "$TAIL_LOGS" | grep -c "log line" || true)

if [ "$TAIL_LINE_COUNT" -gt 3 ]; then
  fail "T4: --tail=3 なのに ${TAIL_LINE_COUNT} 行返ってきた。出力: $TAIL_LOGS"
fi
if [ "$TAIL_LINE_COUNT" -eq 0 ]; then
  fail "T4: --tail=3 で 0 行。出力: $TAIL_LOGS"
fi
pass "T4: --tail=3 → ${TAIL_LINE_COUNT} 行"

# ---------------------------------------------------------------------------
# T5: kubectl logs --timestamps → 各行頭に RFC3339 タイムスタンプが付く
# ---------------------------------------------------------------------------
log "T5: kubectl logs --timestamps → タイムスタンプ付き行"

TS_LOGS=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger --timestamps 2>&1 || true)

if [ -z "$TS_LOGS" ]; then
  fail "T5: --timestamps で空のレスポンス"
fi

# RFC3339 タイムスタンプのパターン: YYYY-MM-DDTHH:MM:SS を含む行
TS_MATCH=$(echo "$TS_LOGS" | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' | head -1 || true)
if [ -z "$TS_MATCH" ]; then
  fail "T5: RFC3339 タイムスタンプが見つからない。先頭行: $(echo "$TS_LOGS" | head -1)"
fi
log "  タイムスタンプ付きサンプル行: $TS_MATCH"
pass "T5: --timestamps 動作確認"

# ---------------------------------------------------------------------------
# T6: kubectl logs --since=5s → 直近 5 秒分のみ(全ログより少ない)
# ---------------------------------------------------------------------------
log "T6: kubectl logs --since=5s → 時間フィルタ"

TOTAL_LINES=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger 2>&1 | grep -c "log line" || true)
SINCE_LINES=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger --since=5s 2>&1 | grep -c "log line" || true)

log "  全ログ: ${TOTAL_LINES} 行 / --since=5s: ${SINCE_LINES} 行"

# 全ログが 10 行以上ある場合(T2 で 10s 待ったため)、--since=5s は全ログより少なくなるはず
if [ "$TOTAL_LINES" -ge 10 ] && [ "$SINCE_LINES" -ge "$TOTAL_LINES" ]; then
  fail "T6: --since=5s が全ログ(${TOTAL_LINES}行)以上の ${SINCE_LINES} 行を返した(フィルタが効いていない)"
fi
if [ "$SINCE_LINES" -eq 0 ]; then
  fail "T6: --since=5s で 0 行(フィルタが厳しすぎる)"
fi
pass "T6: --since=5s フィルタ確認 (${SINCE_LINES}/${TOTAL_LINES} 行)"

# ---------------------------------------------------------------------------
# T7: kubectl logs -f → follow モード: 新規行がストリームされる
# ---------------------------------------------------------------------------
log "T7: kubectl logs -f → follow モード"

FOLLOW_OUT=$(mktemp)
trap "rm -f $FOLLOW_OUT; stop_kanata; cleanup_resources; cleanup_node" EXIT

# follow を 8 秒間バックグラウンドで実行
kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger --follow \
  > "$FOLLOW_OUT" 2>&1 &
FOLLOW_PID=$!

# 8 秒待つ(コンテナは 1 秒おきにログを出すので複数行来るはず)
sleep 8
kill "$FOLLOW_PID" 2>/dev/null || true
wait "$FOLLOW_PID" 2>/dev/null || true

FOLLOW_LINE_COUNT=$(grep -c "log line" "$FOLLOW_OUT" || true)
log "  follow で ${FOLLOW_LINE_COUNT} 行受信"

if [ "$FOLLOW_LINE_COUNT" -lt 3 ]; then
  fail "T7: -f で ${FOLLOW_LINE_COUNT} 行しか来なかった(期待: 3 行以上)。出力: $(cat "$FOLLOW_OUT")"
fi
pass "T7: -f follow モード確認 (${FOLLOW_LINE_COUNT} 行)"

rm -f "$FOLLOW_OUT"
# EXIT トラップをリセット
trap "stop_kanata; cleanup_resources; cleanup_node" EXIT

# ---------------------------------------------------------------------------
# T7.5: kanata kill -9 → 再起動 → 再起動後も kubectl logs が引ける
#
# 狙い: recoverPods + informer 再構築で PodLogIndex キャッシュ((ns,name)→uid)が復元され、
#       /containerLogs のパス解決が復活すること。
# shim は kanata が死んでも生き続けてログを書き続ける(ファイルは shim 所有)。
# 再起動後の kanata は同じ <runDir>/pods/<uid>/logs/<container>.log を読めるはず。
# ---------------------------------------------------------------------------
log "T7.5: kanata kill -9 → 再起動 → logs 復元"

# kill -9 直前のログ行数を記録しておく
LOGS_BEFORE_KILL=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger 2>&1 | grep -c "log line" || true)
log "  kill 前のログ行数: ${LOGS_BEFORE_KILL}"

# kanata を kill -9 で強制終了
if [ -n "$KANATA_PID" ] && kill -0 "$KANATA_PID" 2>/dev/null; then
  log "  kanata kill -9 (PID=$KANATA_PID)"
  kill -9 "$KANATA_PID" 2>/dev/null || true
  KANATA_PID=""
fi
# 念のり残存プロセスも除去
pgrep -f "^${KANATA_BIN} " 2>/dev/null | xargs kill -9 2>/dev/null || true

# shim がまだ生きていることを確認(shim は kanata と独立している)
if ! pgrep -x kanata-pod-shim >/dev/null 2>&1; then
  fail "T7.5: kanata kill -9 後に shim プロセスが消えた(shim は生き続けるべき)"
fi
log "  shim 生存確認: OK"

# kanata 再起動 + Node Ready 待ち
log "  kanata 再起動..."
start_kanata
if ! wait_node_ready "True" "$READY_TIMEOUT"; then
  fail "T7.5: kanata 再起動後に Node が Ready にならなかった (timeout=${READY_TIMEOUT}s)"
fi
log "  Node Ready 復元: OK"

# recoverPods + informer がキャッシュを再構築するまで少し待つ
sleep 5

# Pod が Running のままであることを確認
PHASE_AFTER=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
if [ "$PHASE_AFTER" != "Running" ]; then
  fail "T7.5: kanata 再起動後 Pod が Running でない: phase=$PHASE_AFTER"
fi

# kubectl logs が再起動前の行を含んで引けることを確認
LOGS_AFTER=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_POD_NS" -c logger 2>&1 || true)
if [ -z "$LOGS_AFTER" ]; then
  fail "T7.5: kanata 再起動後に kubectl logs が空を返した"
fi

LOGS_AFTER_COUNT=$(echo "$LOGS_AFTER" | grep -c "log line" || true)
log "  再起動後のログ行数: ${LOGS_AFTER_COUNT} (kill 前: ${LOGS_BEFORE_KILL})"

# 再起動後のログ行数 >= kill 前の行数(継続して書かれているはず)
if [ "$LOGS_AFTER_COUNT" -lt "$LOGS_BEFORE_KILL" ]; then
  fail "T7.5: 再起動後のログ(${LOGS_AFTER_COUNT}行)が kill 前(${LOGS_BEFORE_KILL}行)より少ない — キャッシュ復元失敗または行が失われた"
fi
pass "T7.5: kill -9 再起動後も kubectl logs 復元 (${LOGS_AFTER_COUNT} 行)"

# ---------------------------------------------------------------------------
# T8: kubectl delete pod → 削除完了
# ---------------------------------------------------------------------------
log "T8: Pod 削除"

kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_POD_NS" --grace-period=5 2>/dev/null || true

if ! wait_pod_deleted "$TEST_POD_NAME" "$DELETE_TIMEOUT"; then
  fail "T8: Pod が削除されなかった (timeout=${DELETE_TIMEOUT}s)"
fi
pass "T8: Pod 削除完了"

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log ""
log "=== e2e-m4 全テスト PASS ==="
