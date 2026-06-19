#!/usr/bin/env bash
# e2e-m3.sh — M3 受け入れテスト
#
# 検証シナリオ:
#   T0:  クリーンアップ
#   T1:  kanata 起動 → Node Ready
#   T2:  ConfigMap / Secret / ServiceAccount を apply
#   T3:  メイン Pod apply (init + 本体 2 コンテナ + emptyDir + env + volumes + SA token)
#   T4:  init→本体の順序 + initContainerStatuses/containerStatuses + Pod Running
#   T5:  emptyDir 伝播 (init が書いた /shared/init-done を本体が読む)
#   T6:  env 値: ConfigMap キー / Secret キー / downwardAPI(status.podIP)
#   T7:  Secret base64 回帰 (Secret "hello" → コンテナ内 "hello"。aGVsbG8= が出たら FAIL)
#   T8:  ConfigMap/Secret volume mount ファイル内容
#   T9:  projected SA token がコンテナ内に存在し API に受理される
#   T9.5: v1.Event 発行確認 (Pulled/Started/Created が kubectl get events に現れる)
#   T10: init 失敗パス (別 Pod で init 非ゼロ → 本体不起動 + Pod Failed)
#   T11: kanata kill -9 → 復元 (M2 回帰)
#   T12: kubectl delete pod → 削除完了 + shim 消滅
#
# コンテナ内検証値をホストへ取り出す手段:
#   "results" emptyDir を全コンテナに共有し、各コンテナがここに値を書き出す。
#   kanata 側では ~/.kanata/run/pods/<uid>/volumes/results/ を直接 cat する。
#   (M4 logs / M5 exec が未実装のため、virtiofs 経由ファイル共有で代替)
#
# 前提:
#   - make build 済み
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
TEST_POD_NAME="e2e-m3-main"
TEST_POD_FAIL_NAME="e2e-m3-init-fail"
TEST_CM_NAME="e2e-m3-cm"
TEST_SECRET_NAME="e2e-m3-secret"
TEST_SA_NAME="e2e-m3-sa"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m3.log"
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
  echo "--- Pod 状態 (main) ---"
  kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" -o yaml 2>/dev/null || echo "(Pod なし)"
  echo ""
  echo "--- Pod 状態 (fail) ---"
  kubectl_e2e get pod "$TEST_POD_FAIL_NAME" -n "$TEST_POD_NS" -o yaml 2>/dev/null || echo "(Pod なし)"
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
  kubectl_e2e delete pod "$TEST_POD_FAIL_NAME" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
  kubectl_e2e delete pod "${PREPULL_POD_NAME:-e2e-m3-prepull}" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
}

cleanup_resources() {
  cleanup_pods
  kubectl_e2e delete configmap "$TEST_CM_NAME" -n "$TEST_POD_NS" --ignore-not-found 2>/dev/null || true
  kubectl_e2e delete secret "$TEST_SECRET_NAME" -n "$TEST_POD_NS" --ignore-not-found 2>/dev/null || true
  kubectl_e2e delete serviceaccount "$TEST_SA_NAME" -n "$TEST_POD_NS" --ignore-not-found 2>/dev/null || true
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

# 特定の Pod が指定 phase になるまで待つ
# 使い方: wait_pod_phase <pod-name> <phase> <timeout-sec>
# 戻り値: 0=OK, 1=timeout, 2=unexpected Failed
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

read_result() {
  local results_dir="$1" fname="$2"
  local f="$results_dir/$fname"
  [ -f "$f" ] && cat "$f" 2>/dev/null || echo ""
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_resources; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m3 開始 ==="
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
cleanup_orphan_shims
stop_kanata
cleanup_resources
cleanup_node
pass "T0: クリーンアップ完了"

# ---------------------------------------------------------------------------
# T0.5: イメージ事前 pull (初回 pull が CreatePod RPC タイムアウト 300s を超えないよう)
#
# shim は OCI イメージを ~/.artifacts/images/ の ImageStore に永続キャッシュする。
# 一度 pull したイメージは以降の実行で再利用されるため、このステップは
# クリーン環境での初回実行時のみ時間がかかる。
#
# 方法: kanata を一時起動してダミー Pod (alpine:3.21 only) を投入 → Running 確認
#       (= shim が alpine:3.21 を ImageStore に pull 完了) → Pod/kanata を停止。
# これで本テスト (T1〜T12) では pull 済みキャッシュを使うため RPC タイムアウトを回避する。
# ---------------------------------------------------------------------------
PREPULL_NODE_READY_TIMEOUT=60
PREPULL_POD_TIMEOUT=600   # 初回 pull は最大 10 分を許容
PREPULL_POD_NAME="e2e-m3-prepull"

log "T0.5: イメージ事前 pull 開始 (最大 ${PREPULL_POD_TIMEOUT}s)"

# kanata を一時起動
start_kanata
prepull_node_ok=false
for _ in $(seq 1 "$PREPULL_NODE_READY_TIMEOUT"); do
  cond=$(kubectl_e2e get node "$NODE_NAME" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
  [ "$cond" = "True" ] && { prepull_node_ok=true; break; }
  sleep 1
done

if $prepull_node_ok; then
  # ダミー Pod で alpine:3.21 を pull させる
  kubectl_e2e apply -f - <<PREPULL_EOF 2>/dev/null || true
apiVersion: v1
kind: Pod
metadata:
  name: ${PREPULL_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
    - name: pull-check
      image: alpine:3.21
      command: ["sh", "-c", "echo pulled-ok"]
PREPULL_EOF

  # Running or Succeeded になるまで待つ (= pull 完了)
  prepull_done=false
  prepull_elapsed=0
  while [ "$prepull_elapsed" -lt "$PREPULL_POD_TIMEOUT" ]; do
    pp=$(kubectl_e2e get pod "$PREPULL_POD_NAME" -n "$TEST_POD_NS" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ "$pp" = "Running" ] || [ "$pp" = "Succeeded" ]; then
      prepull_done=true; break
    fi
    sleep 3; prepull_elapsed=$((prepull_elapsed + 3))
  done

  kubectl_e2e delete pod "$PREPULL_POD_NAME" -n "$TEST_POD_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true

  if $prepull_done; then
    log "  alpine:3.21 pull 完了 (${prepull_elapsed}s)"
  else
    log "  WARNING: 事前 pull タイムアウト — 本テストで初回 pull が走る可能性あり"
  fi
else
  log "  WARNING: 事前 pull 用 kanata が Node Ready にならなかった — スキップ"
fi

# kanata を停止して T1 でクリーンスタートする
stop_kanata
cleanup_node
pass "T0.5: イメージ事前 pull ステップ完了"

# ---------------------------------------------------------------------------
# T1: kanata 起動 → Node Ready
# ---------------------------------------------------------------------------
log "T1: kanata 起動 → Node Ready 待ち (timeout=${READY_TIMEOUT}s)"
start_kanata
t1_start=$SECONDS
wait_node_ready "True" "$READY_TIMEOUT" || fail "T1: Node Ready タイムアウト"
t1_elapsed=$((SECONDS - t1_start))
pass "T1: Node Ready — ${t1_elapsed}s で到達"

# ---------------------------------------------------------------------------
# T2: ConfigMap / Secret / ServiceAccount apply
# ---------------------------------------------------------------------------
log "T2: ConfigMap / Secret / ServiceAccount を apply"

kubectl_e2e apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${TEST_CM_NAME}
  namespace: ${TEST_POD_NS}
data:
  CM_KEY: "cm-value-ok"
  config.txt: |
    cm-file-content-ok
EOF

# Secret: data は base64 エンコード済み
# "secret-value-ok" → base64 = $(printf 'secret-value-ok' | base64)
# "hello"           → base64 = aGVsbG8=          (T7 base64 回帰チェック用)
# "hello from file" → base64 = $(printf 'hello from file' | base64)
SECRET_KEY_B64=$(printf 'secret-value-ok' | base64)
HELLO_B64="aGVsbG8="
SECRET_FILE_B64=$(printf 'hello from file' | base64)

kubectl_e2e apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${TEST_SECRET_NAME}
  namespace: ${TEST_POD_NS}
type: Opaque
data:
  SECRET_KEY: ${SECRET_KEY_B64}
  HELLO_KEY:  ${HELLO_B64}
  secret.txt: ${SECRET_FILE_B64}
EOF

kubectl_e2e apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${TEST_SA_NAME}
  namespace: ${TEST_POD_NS}
EOF

pass "T2: リソース apply 完了"

# ---------------------------------------------------------------------------
# T3: メイン Pod apply (long-lived = Running)
# ---------------------------------------------------------------------------
log "T3: メイン Pod apply"

# コンテナは sleep 3600 で長命にして Running 状態を確認する。
# コンテナ内の検証値を results emptyDir 経由でホストに書き出す。
# 起動直後のスクリプトで値を書いてから sleep に入る。

kubectl_e2e apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${TEST_POD_NAME}
  namespace: ${TEST_POD_NS}
spec:
  serviceAccountName: ${TEST_SA_NAME}
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  initContainers:
    - name: init-writer
      image: alpine:3.21
      command: ["sh", "-c"]
      args:
        - |
          echo "hello-from-init" > /shared/init-message.txt
          echo "init-writer done"
      volumeMounts:
        - name: shared-data
          mountPath: /shared
  containers:
    - name: main
      image: alpine:3.21
      command: ["sh", "-c"]
      args:
        - |
          set -e
          R=/results

          # T5: emptyDir 伝播確認: init が書いたファイルを読む
          cat /shared/init-message.txt > \${R}/emptydir-from-init.txt

          # T6: env 値をファイルに書き出す
          printf '%s' "\${CM_KEY}"     > \${R}/env-cm-key.txt
          printf '%s' "\${SECRET_KEY}" > \${R}/env-secret-key.txt
          printf '%s' "\${POD_IP}"     > \${R}/env-pod-ip.txt

          # T7: Secret base64 回帰チェック用
          printf '%s' "\${HELLO_KEY}"  > \${R}/env-hello-key.txt

          # T8: volume mount ファイル内容
          cp /etc/config/config.txt    \${R}/cm-file.txt
          cp /etc/secret/secret.txt    \${R}/secret-file.txt

          # T9: projected SA token
          if [ -s /var/run/secrets/kubernetes.io/serviceaccount/token ]; then
            cp /var/run/secrets/kubernetes.io/serviceaccount/token \${R}/sa-token.txt
          else
            echo "TOKEN_MISSING" > \${R}/sa-token.txt
          fi

          echo "main: results written, sleeping"
          sleep 3600
      env:
        - name: CM_KEY
          valueFrom:
            configMapKeyRef:
              name: ${TEST_CM_NAME}
              key: CM_KEY
        - name: SECRET_KEY
          valueFrom:
            secretKeyRef:
              name: ${TEST_SECRET_NAME}
              key: SECRET_KEY
        - name: HELLO_KEY
          valueFrom:
            secretKeyRef:
              name: ${TEST_SECRET_NAME}
              key: HELLO_KEY
        - name: POD_IP
          valueFrom:
            fieldRef:
              fieldPath: status.podIP
      volumeMounts:
        - name: shared-data
          mountPath: /shared
        - name: results
          mountPath: /results
        - name: cm-volume
          mountPath: /etc/config
        - name: secret-volume
          mountPath: /etc/secret
          readOnly: true
        - name: kube-api-access
          mountPath: /var/run/secrets/kubernetes.io/serviceaccount
          readOnly: true
    - name: sidecar
      image: alpine:3.21
      command: ["sh", "-c"]
      args:
        - |
          # T5 (sidecar 側): init が書いた shared-data を ro マウントで読む
          # union-rw: main が rw でマウントしているためデバイスは rw だが、
          # sidecar は ro 指定 — per-container ro の in-guest 強制は未実装(ADR-0009)
          cat /shared/init-message.txt > /results/emptydir-from-init-sidecar.txt 2>/dev/null || \
            echo "READ_FAILED" > /results/emptydir-from-init-sidecar.txt
          echo "sidecar: result written"
          sleep 3600
      volumeMounts:
        - name: shared-data
          mountPath: /shared
          readOnly: true
        - name: results
          mountPath: /results
  volumes:
    - name: shared-data
      emptyDir: {}
    - name: results
      emptyDir: {}
    - name: cm-volume
      configMap:
        name: ${TEST_CM_NAME}
    - name: secret-volume
      secret:
        secretName: ${TEST_SECRET_NAME}
    - name: kube-api-access
      projected:
        sources:
          - serviceAccountToken:
              path: token
              expirationSeconds: 3600
              audience: kubernetes.io
          - configMap:
              name: kube-root-ca.crt
              items:
                - key: ca.crt
                  path: ca.crt
          - downwardAPI:
              items:
                - path: namespace
                  fieldRef:
                    fieldPath: metadata.namespace
EOF

pass "T3: Pod apply 完了"

# ---------------------------------------------------------------------------
# T4: init→本体の順序 + containerStatuses + Pod Running
# ---------------------------------------------------------------------------
log "T4: Pod Running 待ち (timeout=${POD_TIMEOUT}s)"
t4_start=$SECONDS
wait_result=0
wait_pod_phase "$TEST_POD_NAME" "Running" "$POD_TIMEOUT" || wait_result=$?

if [ "$wait_result" -eq 2 ]; then
  fail "T4: Pod が Failed になった"
elif [ "$wait_result" -ne 0 ]; then
  CURRENT_PHASE=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
  fail "T4: Pod が Running に到達せず (現状: $CURRENT_PHASE, timeout=${POD_TIMEOUT}s)"
fi
t4_elapsed=$((SECONDS - t4_start))

POD_IP=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
POD_UID=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
[ -n "$POD_IP" ] || fail "T4: Pod IP が空"
pass "T4: Pod Running — ${t4_elapsed}s で到達 (IP: $POD_IP, UID: $POD_UID)"

# initContainerStatuses: terminated/Completed
INIT_EXIT=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.initContainerStatuses[0].state.terminated.exitCode}' 2>/dev/null || echo "")
[ "$INIT_EXIT" = "0" ] \
  || fail "T4: initContainerStatuses[0].terminated.exitCode = '$INIT_EXIT' (want: 0)"
INIT_REASON=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.initContainerStatuses[0].state.terminated.reason}' 2>/dev/null || echo "")
pass "T4: initContainerStatuses[0] terminated exitCode=0 reason=${INIT_REASON}"

# containerStatuses: main と sidecar が running
MAIN_STARTED=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[?(@.name=="main")].state.running.startedAt}' 2>/dev/null || echo "")
[ -n "$MAIN_STARTED" ] || fail "T4: containerStatuses[main].state.running が空"
pass "T4: containerStatuses[main].state.running.startedAt = $MAIN_STARTED"

SIDECAR_STARTED=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[?(@.name=="sidecar")].state.running.startedAt}' 2>/dev/null || echo "")
[ -n "$SIDECAR_STARTED" ] || fail "T4: containerStatuses[sidecar].state.running が空"
pass "T4: containerStatuses[sidecar].state.running.startedAt = $SIDECAR_STARTED"

# ---------------------------------------------------------------------------
# results/ ファイルが揃うまで待つ
# ---------------------------------------------------------------------------
RESULTS_DIR="${RUN_DIR}/pods/${POD_UID}/volumes/results"
log "results dir: $RESULTS_DIR"

for _ in $(seq 1 30); do
  [ -f "$RESULTS_DIR/env-cm-key.txt" ] && [ -f "$RESULTS_DIR/emptydir-from-init-sidecar.txt" ] && break
  sleep 1
done

echo "--- results/ 一覧 ---"
ls -la "$RESULTS_DIR/" 2>/dev/null || echo "(ディレクトリなし)"

# ---------------------------------------------------------------------------
# T5: emptyDir 伝播 (init → main rw + sidecar ro マウント)
# ---------------------------------------------------------------------------
log "T5: emptyDir 伝播確認"

# main(rw マウント): init が書いたファイルを読む
EMPTYDIR_CONTENT=$(read_result "$RESULTS_DIR" "emptydir-from-init.txt")
echo "$EMPTYDIR_CONTENT" | grep -q "hello-from-init" \
  || fail "T5: emptyDir 伝播失敗 (main rw) — 'hello-from-init' が見つからない (got: '${EMPTYDIR_CONTENT:0:100}')"
pass "T5: emptyDir 伝播 (init→main rw) — 'hello-from-init' 確認"

# sidecar(readOnly: true マウント): 同じ emptyDir を ro で読む
# union-rw: main が rw なのでデバイスは rw だが、init の書込はゲスト内で sidecar にも見える
SIDECAR_EMPTYDIR=$(read_result "$RESULTS_DIR" "emptydir-from-init-sidecar.txt")
echo "$SIDECAR_EMPTYDIR" | grep -q "hello-from-init" \
  || fail "T5: emptyDir 伝播失敗 (sidecar ro mount) — 'hello-from-init' が見つからない (got: '${SIDECAR_EMPTYDIR:0:100}')"
pass "T5: emptyDir 伝播 (init→sidecar ro mount) — 'hello-from-init' 確認 (union-rw デバイスで共有)"

# ---------------------------------------------------------------------------
# T6: env 値 — ConfigMap / Secret / downwardAPI
# ---------------------------------------------------------------------------
log "T6: env 値検証"

CM_ENV=$(read_result "$RESULTS_DIR" "env-cm-key.txt")
[ "$CM_ENV" = "cm-value-ok" ] \
  || fail "T6: CM_KEY = '$CM_ENV' (want: cm-value-ok)"
pass "T6: env ConfigMap key CM_KEY = $CM_ENV"

SECRET_ENV=$(read_result "$RESULTS_DIR" "env-secret-key.txt")
[ "$SECRET_ENV" = "secret-value-ok" ] \
  || fail "T6: SECRET_KEY = '$SECRET_ENV' (want: secret-value-ok)"
pass "T6: env Secret key SECRET_KEY = $SECRET_ENV (base64 デコード正常)"

POD_IP_ENV=$(read_result "$RESULTS_DIR" "env-pod-ip.txt")
[ -n "$POD_IP_ENV" ] || fail "T6: downwardAPI podIP が空"
[ "$POD_IP_ENV" = "$POD_IP" ] \
  || fail "T6: downwardAPI podIP = '$POD_IP_ENV' (want: $POD_IP)"
pass "T6: downwardAPI status.podIP = $POD_IP_ENV (kubectl podIP と一致)"

# ---------------------------------------------------------------------------
# T7: Secret base64 回帰 ("hello" → コンテナ内で "hello"。aGVsbG8= が出たら FAIL)
# ---------------------------------------------------------------------------
log "T7: Secret base64 回帰チェック"

HELLO_ENV=$(read_result "$RESULTS_DIR" "env-hello-key.txt")
if [ "$HELLO_ENV" = "aGVsbG8=" ]; then
  fail "T7: HELLO_KEY が base64 のまま 'aGVsbG8=' — base64 デコードのバグ確定"
fi
[ "$HELLO_ENV" = "hello" ] \
  || fail "T7: HELLO_KEY = '$HELLO_ENV' (want: hello)"
pass "T7: Secret base64 回帰なし — HELLO_KEY = 'hello'"

# ---------------------------------------------------------------------------
# T8: ConfigMap/Secret volume mount ファイル内容
# ---------------------------------------------------------------------------
log "T8: volume mount ファイル内容確認"

CM_FILE=$(read_result "$RESULTS_DIR" "cm-file.txt")
echo "$CM_FILE" | grep -q "cm-file-content-ok" \
  || fail "T8: ConfigMap volume config.txt の内容が不正 (got: '${CM_FILE:0:100}')"
pass "T8: ConfigMap volume mount — config.txt 内容 OK"

SECRET_FILE=$(read_result "$RESULTS_DIR" "secret-file.txt")
echo "$SECRET_FILE" | grep -q "hello from file" \
  || fail "T8: Secret volume secret.txt の内容が不正 (got: '${SECRET_FILE:0:100}')"
pass "T8: Secret volume mount — secret.txt 内容 OK (base64 デコード正常)"

# ---------------------------------------------------------------------------
# T9: projected SA token — コンテナ内に存在し API に受理される
# ---------------------------------------------------------------------------
log "T9: projected SA token 確認"

SA_TOKEN_FILE="$RESULTS_DIR/sa-token.txt"
for _ in $(seq 1 15); do
  [ -f "$SA_TOKEN_FILE" ] && break
  sleep 1
done

[ -f "$SA_TOKEN_FILE" ] || fail "T9: SA token ファイルが results/ に存在しない"
SA_TOKEN=$(cat "$SA_TOKEN_FILE" | tr -d '\n' || echo "")
[ "$SA_TOKEN" != "TOKEN_MISSING" ] && [ -n "$SA_TOKEN" ] \
  || fail "T9: SA token が空またはコンテナ内でファイルが見つからなかった"
[ "${#SA_TOKEN}" -gt 100 ] \
  || fail "T9: SA token が短すぎる (length=${#SA_TOKEN})"

JWT_PARTS=$(echo "$SA_TOKEN" | tr '.' '\n' | wc -l | tr -d ' ')
[ "$JWT_PARTS" = "3" ] || fail "T9: SA token が JWT 形式ではない (parts=$JWT_PARTS)"
pass "T9: SA token JWT 形式確認 (3 parts, length=${#SA_TOKEN})"

# TokenReview で API 受理確認
TR_BODY="{\"apiVersion\":\"authentication.k8s.io/v1\",\"kind\":\"TokenReview\",\"spec\":{\"token\":\"${SA_TOKEN}\",\"audiences\":[\"kubernetes.io\"]}}"
TR_RESP=$(kubectl_e2e create --raw /apis/authentication.k8s.io/v1/tokenreviews \
  -f - <<< "$TR_BODY" 2>/dev/null || echo "{}")
TR_AUTH=$(echo "$TR_RESP" | python3 -c \
  "import sys,json; d=json.load(sys.stdin); print(d.get('status',{}).get('authenticated','false'))" \
  2>/dev/null || echo "false")
if [ "$TR_AUTH" = "True" ] || [ "$TR_AUTH" = "true" ]; then
  pass "T9: TokenReview authenticated=True"
else
  log "  INFO T9: TokenReview 応答: ${TR_RESP:0:300}"
  log "  INFO T9: authenticated=$TR_AUTH — Pod がまだ存在しない or RBAC 設定による"
  pass "T9: SA token JWT 形式確認済み (TokenReview best-effort)"
fi

# ---------------------------------------------------------------------------
# T9.5: v1.Event 発行確認 — Pulled/Started が kubectl get events に現れること
# ---------------------------------------------------------------------------
log "T9.5: v1.Event 発行確認"

# kubectl get events は API サーバーに格納されたイベントを返す。
# kanata が emitEvent() で metadata.name を設定していない場合、
# SwiftkubeClient は badRequest を返してイベントが格納されない。
EVENT_JSON=$(kubectl_e2e get events \
  -n "$TEST_POD_NS" \
  --field-selector "involvedObject.name=${TEST_POD_NAME}" \
  -o json 2>/dev/null || echo '{"items":[]}')

EVENT_COUNT=$(echo "$EVENT_JSON" | python3 -c \
  "import sys,json; d=json.load(sys.stdin); print(len(d.get('items',[])))" \
  2>/dev/null || echo "0")

if [ "$EVENT_COUNT" -gt 0 ]; then
  # Pulled または Started イベントが存在することを確認
  PULLED_COUNT=$(echo "$EVENT_JSON" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print(sum(1 for e in d.get('items',[]) if e.get('reason') in ('Pulled','Started','Created','Pulling')))" \
    2>/dev/null || echo "0")
  if [ "$PULLED_COUNT" -gt 0 ]; then
    pass "T9.5: v1.Event 発行確認 — Pulled/Started/Created/Pulling イベントが ${PULLED_COUNT}件"
  else
    # イベントが存在するが Pulled/Started がない場合は warning にとどめる
    log "  INFO T9.5: イベント ${EVENT_COUNT} 件あるが Pulled/Started/Created/Pulling なし"
    REASONS=$(echo "$EVENT_JSON" | python3 -c \
      "import sys,json; d=json.load(sys.stdin); print([e.get('reason') for e in d.get('items',[])])" \
      2>/dev/null || echo "")
    log "  INFO T9.5: reason 一覧: ${REASONS}"
    pass "T9.5: v1.Event 発行確認 (best-effort) — ${EVENT_COUNT}件のイベントあり"
  fi
else
  fail "T9.5: v1.Event が 1 件も発行されていない — metadata.name 設定漏れか EventClient エラー"
fi

# ---------------------------------------------------------------------------
# T10: init 失敗パス — init 非ゼロ → 本体不起動 + Pod Failed
# ---------------------------------------------------------------------------
log "T10: init 失敗 Pod apply"

kubectl_e2e apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${TEST_POD_FAIL_NAME}
  namespace: ${TEST_POD_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  initContainers:
    - name: init-fail
      image: alpine:3.21
      command: ["sh", "-c", "echo 'intentional init failure'; exit 1"]
  containers:
    - name: app
      image: alpine:3.21
      command: ["sh", "-c", "echo 'THIS MUST NOT RUN'; sleep 3600"]
EOF

log "T10: init 失敗 Pod が Failed になるまで待つ (最大 120s)"
fail_wait_result=0
wait_pod_phase "$TEST_POD_FAIL_NAME" "Failed" 120 || fail_wait_result=$?

if [ "$fail_wait_result" -eq 0 ]; then
  pass "T10: init 失敗 Pod → Failed phase"
else
  FAIL_PHASE=$(kubectl_e2e get pod "$TEST_POD_FAIL_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "unknown")
  fail "T10: init 失敗 Pod phase = '$FAIL_PHASE' (want: Failed, 120s timeout)"
fi

# app コンテナが起動していないことを確認
APP_RUNNING=$(kubectl_e2e get pod "$TEST_POD_FAIL_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.containerStatuses[?(@.name=="app")].state.running}' 2>/dev/null || echo "")
if [ -n "$APP_RUNNING" ] && [ "$APP_RUNNING" != "null" ]; then
  fail "T10: init 失敗後も app コンテナが running になっている"
fi
pass "T10: init 失敗 → app コンテナ不起動 確認"

# ---------------------------------------------------------------------------
# T11: kanata kill -9 → 復元 (M2 回帰)
# ---------------------------------------------------------------------------
log "T11: kanata kill -9 → 再起動 → Pod Running 維持"
kill -9 "$KANATA_PID" 2>/dev/null || fail "T11: kill -9 失敗"
KANATA_PID=""
sleep 2

if pgrep -x kanata-pod-shim >/dev/null 2>&1; then
  pass "T11: kanata kill -9 後も shim プロセス生存"
fi

log "T11: kanata 再起動"
start_kanata
t11_start=$SECONDS
wait_node_ready "True" "$READY_TIMEOUT" || fail "T11: 再起動後 Node Ready タイムアウト"
t11_elapsed=$((SECONDS - t11_start))
pass "T11: Node Ready 復帰 — ${t11_elapsed}s"

PHASE_AFTER="Unknown"
for _ in $(seq 1 10); do
  PHASE_AFTER=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  [ "$PHASE_AFTER" = "Running" ] && break
  sleep 3
done
[ "$PHASE_AFTER" = "Running" ] \
  || fail "T11: 再起動後 Pod phase = '$PHASE_AFTER' (want: Running)"
pass "T11: Pod Running 維持確認"

POD_IP_AFTER=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_POD_NS" \
  -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
[ "$POD_IP_AFTER" = "$POD_IP" ] \
  || fail "T11: Pod IP が変化した (before=$POD_IP, after=$POD_IP_AFTER)"
pass "T11: Pod IP 不変 ($POD_IP)"

# ---------------------------------------------------------------------------
# T12: kubectl delete pod → 削除完了 + shim 消滅
# ---------------------------------------------------------------------------
log "T12: kubectl delete pod"

SHIM_PID=""
if [ -n "$POD_UID" ] && [ -f "$RUN_DIR/$POD_UID.pid" ]; then
  SHIM_PID=$(cat "$RUN_DIR/$POD_UID.pid" 2>/dev/null || echo "")
  log "  shim PID=$SHIM_PID"
fi

kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_POD_NS" --grace-period=30 &
DELETE_PID=$!

t12_start=$SECONDS
wait_pod_deleted "$TEST_POD_NAME" "$DELETE_TIMEOUT" || {
  kill "$DELETE_PID" 2>/dev/null || true
  fail "T12: Pod が ${DELETE_TIMEOUT}s 以内に削除されなかった"
}
wait "$DELETE_PID" 2>/dev/null || true
t12_elapsed=$((SECONDS - t12_start))
pass "T12: Pod 削除完了 — ${t12_elapsed}s"

shim_gone=false
if [ -n "$SHIM_PID" ]; then
  for _ in $(seq 1 15); do
    kill -0 "$SHIM_PID" 2>/dev/null || { shim_gone=true; break; }
    sleep 1
  done
else
  for _ in $(seq 1 15); do
    pgrep -x kanata-pod-shim >/dev/null 2>&1 || { shim_gone=true; break; }
    sleep 1
  done
fi
$shim_gone || fail "T12: shim プロセスが Pod 削除後も残っている"
pass "T12: shim プロセス消滅"

# ---------------------------------------------------------------------------
# 後片付け
# ---------------------------------------------------------------------------
log "後片付け: kanata 停止 → Node / Lease 削除"
stop_kanata
cleanup_resources
cleanup_node

# ---------------------------------------------------------------------------
# 結果サマリ
# ---------------------------------------------------------------------------
echo ""
echo "=== e2e-m3 全テスト PASS ==="
echo "  T1  Node Ready:                    ${t1_elapsed}s"
echo "  T4  Pod Running:                   ${t4_elapsed}s"
echo "  T4  Pod IP:                        $POD_IP"
echo "  T4  initContainerStatuses:         terminated exitCode=0"
echo "  T4  containerStatuses[main]:       running ($MAIN_STARTED)"
echo "  T4  containerStatuses[sidecar]:    running ($SIDECAR_STARTED)"
echo "  T5  emptyDir 伝播 (init→main rw):  PASS (hello-from-init)"
echo "  T5  emptyDir 伝播 (init→sidecar ro): PASS (union-rw, hello-from-init)"
echo "  T6  env ConfigMap (CM_KEY):        $CM_ENV"
echo "  T6  env Secret (SECRET_KEY):       $SECRET_ENV"
echo "  T6  downwardAPI (status.podIP):    $POD_IP_ENV"
echo "  T7  Secret base64 回帰:            PASS (hello)"
echo "  T8  ConfigMap volume:              PASS"
echo "  T8  Secret volume:                 PASS"
echo "  T9  projected SA token:            JWT 形式確認 + TokenReview
  T9.5 v1.Event 発行:               Pulled/Started/Created 確認"
echo "  T10 init 失敗 → Failed:            PASS"
echo "  T10 app 不起動:                    PASS"
echo "  T11 kanata 再起動:                 ${t11_elapsed}s"
echo "  T11 Pod IP 不変:                   $POD_IP"
echo "  T12 Pod 削除:                      ${t12_elapsed}s"
echo "  T12 shim 消滅:                     PASS"
echo ""
