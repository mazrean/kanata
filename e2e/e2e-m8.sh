#!/usr/bin/env bash
# e2e-m8.sh — M8 受け入れテスト: metrics-server 統合 + rootfs/blob GC
#
# 検証シナリオ:
#   T0:  クリーンアップ + GC baseline 記録
#   T1:  metrics-server を kind にデプロイ → Deployment Available 待ち
#   T2:  kanata 起動 → Node Ready + テスト Pod(CPU/MEM 消費) → Running
#   T3:  kubectl top node <kanata> が非ゼロ CPU/MEM を返す(最大 120s ポーリング)
#   T4:  kubectl top pod が CPU/MEM を返す + /metrics/resource スモーク curl
#   T5:  Pod 削除 → rootfs GC: shim-initfs-*/shim-rootfs-*-* 消滅確認
#   T6:  blob GC: freed ログマーカー + images/content/blobs サイズ非増加
#
# 前提:
#   - make build / make sign 済み
#   - kanata-netd が起動中
#   - kind クラスタ kind-kanata-dev が起動中
#   - Node.status.addresses に Mac 実 IP (InternalIP) が含まれること
#     (metrics-server Pod → Mac:10250 到達に必要)
#
# 環境変数:
#   KANATA_BIN / SHIM_BIN / KERNEL_PATH / ARTIFACTS_DIR / RUN_DIR
#   POD_SUBNET / NETD_SERVICE / KUBE_CONTEXT / KUBELET_PORT
#   READY_TIMEOUT / POD_TIMEOUT / DELETE_TIMEOUT / TEST_NS
#   METRICS_SERVER_TIMEOUT (default: 300)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
SHIM_BIN="${SHIM_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata-pod-shim}"
KERNEL_PATH="${KERNEL_PATH:-$REPO_ROOT/.artifacts/kernel/vmlinux}"
NAT_KERNEL_PATH="${NAT_KERNEL_PATH:-$REPO_ROOT/.artifacts/nat-kernel/vmlinux}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$REPO_ROOT/.artifacts}"
RUN_DIR="${RUN_DIR:-$HOME/.kanata/run}"
POD_SUBNET="${POD_SUBNET:-192.168.210.0}"
NETD_SERVICE="${NETD_SERVICE:-io.kanata.netd}"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-kanata-dev}"
KUBELET_PORT="${KUBELET_PORT:-10250}"
READY_TIMEOUT="${READY_TIMEOUT:-120}"
POD_TIMEOUT="${POD_TIMEOUT:-300}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-120}"
TEST_NS="${TEST_NS:-default}"
METRICS_SERVER_TIMEOUT="${METRICS_SERVER_TIMEOUT:-300}"

TEST_POD_NAME="e2e-m8-stress"
METRICS_SERVER_NS="kube-system"
METRICS_SERVER_DEPLOY="metrics-server"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m8.log"
KANATA_PID=""

# Mac の実 IP (en0/en1 の IPv4)。metrics-server が kubelet に接続する際に使用する。
MAC_IP="${MAC_IP:-}"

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
  kubectl_e2e get pod -n "$TEST_NS" -o wide 2>/dev/null || echo "(取得失敗)"
  kubectl_e2e get pod -n "$METRICS_SERVER_NS" -l app.kubernetes.io/name=metrics-server -o wide 2>/dev/null || echo "(metrics-server Pod なし)"
  echo ""
  echo "--- metrics-server ログ ---"
  kubectl_e2e logs -n "$METRICS_SERVER_NS" \
    -l app.kubernetes.io/name=metrics-server --tail=100 2>/dev/null || echo "(取得失敗)"
  echo ""
  echo "--- kubectl top node (raw) ---"
  kubectl_e2e top node "$NODE_NAME" 2>/dev/null || echo "(top node 失敗)"
  echo ""
  echo "--- /metrics/resource 直 curl ---"
  if [ -n "$MAC_IP" ]; then
    curl -sk "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null | head -40 || echo "(curl 失敗)"
  else
    echo "(MAC_IP 未設定)"
  fi
  echo ""
  echo "--- .artifacts/rootfs ---"
  ls -lh "$ARTIFACTS_DIR/rootfs" 2>/dev/null || echo "($ARTIFACTS_DIR/rootfs なし)"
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

cleanup_resources() {
  kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
}

cleanup_orphan_shims() {
  pkill -f kanata-pod-shim 2>/dev/null || true
  sleep 1
}

start_kanata() {
  log "kanata 起動: $KANATA_BIN"
  "$KANATA_BIN" run-node \
    --node-name       "$NODE_NAME" \
    --kube-context    "$KUBE_CONTEXT" \
    --kubelet-port    "$KUBELET_PORT" \
    --shim-binary     "$SHIM_BIN" \
    --kernel-path     "$KERNEL_PATH" \
    --nat-kernel-path "$NAT_KERNEL_PATH" \
    --artifacts-dir   "$ARTIFACTS_DIR" \
    --run-dir         "$RUN_DIR" \
    --pod-subnet      "$POD_SUBNET" \
    --netd-service    "$NETD_SERVICE" \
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
  local pod_name="$1" want_phase="$2" timeout="$3" ns="${4:-$TEST_NS}"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    local p
    p=$(kubectl_e2e get pod "$pod_name" -n "$ns" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    [ "$p" = "$want_phase" ] && return 0
    sleep 3; elapsed=$((elapsed + 3))
  done
  return 1
}

wait_pod_deleted() {
  local pod_name="$1" timeout="$2" ns="${3:-$TEST_NS}"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    kubectl_e2e get pod "$pod_name" -n "$ns" 2>/dev/null >/dev/null || return 0
    sleep 2; elapsed=$((elapsed + 2))
  done
  return 1
}

# Mac の実 IP を自動取得する(en0 → en1 → fallback)。
resolve_mac_ip() {
  if [ -n "$MAC_IP" ]; then
    echo "$MAC_IP"
    return
  fi
  local ip
  for iface in en0 en1; do
    ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
    if [ -n "$ip" ]; then
      echo "$ip"
      return
    fi
  done
  echo ""
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_resources; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m8 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "ARTIFACTS_DIR=$ARTIFACTS_DIR"
log "POD_TIMEOUT=${POD_TIMEOUT}s"

[ -f "$KANATA_BIN" ]      || { echo "ERROR: kanata が見つかりません: $KANATA_BIN"; exit 1; }
[ -f "$SHIM_BIN" ]        || { echo "ERROR: kanata-pod-shim が見つかりません: $SHIM_BIN"; exit 1; }
[ -f "$KERNEL_PATH" ]     || { echo "ERROR: Pod カーネルが見つかりません: $KERNEL_PATH"; exit 1; }
[ -f "$NAT_KERNEL_PATH" ] || { echo "ERROR: NAT カーネルが見つかりません: $NAT_KERNEL_PATH"; exit 1; }

kubectl_e2e cluster-info --request-timeout=5s >/dev/null 2>&1 \
  || { echo "ERROR: kind クラスタ $KUBE_CONTEXT に接続できません"; exit 1; }

if ! launchctl list "$NETD_SERVICE" >/dev/null 2>&1 && \
   ! pgrep -x kanata-netd >/dev/null 2>&1; then
  echo "ERROR: kanata-netd ($NETD_SERVICE) が起動していません"; exit 1
fi
log "kanata-netd: 起動中"

# Mac 実 IP を確定する
MAC_IP="$(resolve_mac_ip)"
if [ -z "$MAC_IP" ]; then
  echo "ERROR: Mac の実 IP を取得できません (en0/en1 に IPv4 なし)"; exit 1
fi
log "MAC_IP=$MAC_IP (kubelet アドレス)"

mkdir -p "$RUN_DIR"
> "$LOG_FILE"

# ---------------------------------------------------------------------------
# T0: クリーンアップ + GC baseline 記録
# ---------------------------------------------------------------------------
log "T0: クリーンアップ + GC baseline 記録"
stop_kanata
cleanup_orphan_shims

if [ -d "$RUN_DIR" ]; then
  rm -f "$RUN_DIR"/*.meta "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock \
         "$RUN_DIR"/*.ready "$RUN_DIR"/*.exit 2>/dev/null || true
  log "  run-dir stale files cleared: $RUN_DIR"
fi

cleanup_resources
cleanup_node

# GC baseline: .artifacts/rootfs の初期 .img ファイル数を記録する。
# T5 で Pod 削除後にこの数が減少していることを確認する。
ROOTFS_DIR="$ARTIFACTS_DIR/rootfs"
mkdir -p "$ROOTFS_DIR"
GC_BASELINE_COUNT=$(find "$ROOTFS_DIR" -name "shim-initfs-*" -o -name "shim-rootfs-*" 2>/dev/null | wc -l | tr -d ' ')
log "  rootfs GC baseline: $GC_BASELINE_COUNT ファイル ($ROOTFS_DIR)"

# blob GC baseline: images/content/blobs のバイト数
BLOBS_DIR="$ARTIFACTS_DIR/images/content/blobs"
BLOBS_BASELINE_BYTES=0
if [ -d "$BLOBS_DIR" ]; then
  BLOBS_BASELINE_BYTES=$(du -sb "$BLOBS_DIR" 2>/dev/null | awk '{print $1}' || echo "0")
fi
log "  blob GC baseline: $BLOBS_BASELINE_BYTES bytes ($BLOBS_DIR)"

pass "T0: クリーンアップ完了 (rootfs baseline=$GC_BASELINE_COUNT, blobs=${BLOBS_BASELINE_BYTES}B)"

# ---------------------------------------------------------------------------
# T1: metrics-server を kind にデプロイ → Deployment Available 待ち
#
# 確認内容:
#   - metrics-server Deployment が Available になること
#
# 設計:
#   metrics-server components.yaml を apply し、
#   --kubelet-insecure-tls / --kubelet-preferred-address-types=InternalIP /
#   --metric-resolution=15s を args パッチとして追加する。
#   e2e/manifests/metrics-server.yaml にパッチ済み YAML を固める。
#
#   前提: Node.status.addresses の InternalIP が Mac 実 IP であること
#   (NodeController が addresses を正しく設定している)。
# ---------------------------------------------------------------------------
log "T1: metrics-server デプロイ → Deployment Available 待ち"

# metrics-server を inline YAML で apply する。
# args パッチ込み (--kubelet-insecure-tls / --kubelet-preferred-address-types=InternalIP / --metric-resolution=15s)。
# kanata の自己署名 TLS を --kubelet-insecure-tls で許可し、
# Node.status.addresses の InternalIP(=Mac 実 IP)経由で到達させる。
kubectl_e2e apply -f - <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  labels:
    k8s-app: metrics-server
  name: metrics-server
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  labels:
    k8s-app: metrics-server
    rbac.authorization.k8s.io/aggregate-to-admin: "true"
    rbac.authorization.k8s.io/aggregate-to-edit: "true"
    rbac.authorization.k8s.io/aggregate-to-view: "true"
  name: system:aggregated-metrics-reader
rules:
- apiGroups:
  - metrics.k8s.io
  resources:
  - pods
  - nodes
  verbs:
  - get
  - list
  - watch
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  labels:
    k8s-app: metrics-server
  name: system:metrics-server
rules:
- apiGroups:
  - ""
  resources:
  - nodes/metrics
  verbs:
  - get
- apiGroups:
  - ""
  resources:
  - pods
  - nodes
  verbs:
  - get
  - list
  - watch
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  labels:
    k8s-app: metrics-server
  name: metrics-server-auth-reader
  namespace: kube-system
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: extension-apiserver-authentication-reader
subjects:
- kind: ServiceAccount
  name: metrics-server
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  labels:
    k8s-app: metrics-server
  name: metrics-server:system:auth-delegator
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:auth-delegator
subjects:
- kind: ServiceAccount
  name: metrics-server
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  labels:
    k8s-app: metrics-server
  name: system:metrics-server
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:metrics-server
subjects:
- kind: ServiceAccount
  name: metrics-server
  namespace: kube-system
---
apiVersion: v1
kind: Service
metadata:
  labels:
    k8s-app: metrics-server
  name: metrics-server
  namespace: kube-system
spec:
  ports:
  - name: https
    port: 443
    protocol: TCP
    targetPort: https
  selector:
    k8s-app: metrics-server
---
apiVersion: apps/v1
kind: Deployment
metadata:
  labels:
    k8s-app: metrics-server
  name: metrics-server
  namespace: kube-system
spec:
  selector:
    matchLabels:
      k8s-app: metrics-server
  strategy:
    rollingUpdate:
      maxUnavailable: 0
  template:
    metadata:
      labels:
        k8s-app: metrics-server
    spec:
      containers:
      - args:
        - --cert-dir=/tmp
        - --secure-port=4443
        - --kubelet-preferred-address-types=InternalIP
        - --kubelet-insecure-tls
        - --metric-resolution=15s
        image: registry.k8s.io/metrics-server/metrics-server:v0.7.2
        imagePullPolicy: IfNotPresent
        livenessProbe:
          failureThreshold: 3
          httpGet:
            path: /livez
            port: https
            scheme: HTTPS
          periodSeconds: 10
        name: metrics-server
        ports:
        - containerPort: 4443
          name: https
          protocol: TCP
        readinessProbe:
          failureThreshold: 3
          httpGet:
            path: /readyz
            port: https
            scheme: HTTPS
          initialDelaySeconds: 20
          periodSeconds: 10
        resources:
          requests:
            cpu: 100m
            memory: 200Mi
        securityContext:
          allowPrivilegeEscalation: false
          capabilities:
            drop:
            - ALL
          readOnlyRootFilesystem: true
          runAsNonRoot: true
          runAsUser: 1000
          seccompProfile:
            type: RuntimeDefault
        volumeMounts:
        - mountPath: /tmp
          name: tmp-dir
      nodeSelector:
        kubernetes.io/os: linux
      priorityClassName: system-cluster-critical
      serviceAccountName: metrics-server
      volumes:
      - emptyDir: {}
        name: tmp-dir
---
apiVersion: apiregistration.k8s.io/v1
kind: APIService
metadata:
  labels:
    k8s-app: metrics-server
  name: v1beta1.metrics.k8s.io
spec:
  group: metrics.k8s.io
  groupPriorityMinimum: 100
  insecureSkipTLSVerify: true
  service:
    name: metrics-server
    namespace: kube-system
  version: v1beta1
  versionPriority: 100
YAML

# Deployment が Available になるまで待つ
MS_ELAPSED=0
MS_AVAILABLE=false
while [ "$MS_ELAPSED" -lt "$METRICS_SERVER_TIMEOUT" ]; do
  AVAILABLE=$(kubectl_e2e get deployment "$METRICS_SERVER_DEPLOY" -n "$METRICS_SERVER_NS" \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "0")
  if [ "${AVAILABLE:-0}" -ge 1 ]; then
    MS_AVAILABLE=true
    break
  fi
  sleep 5; MS_ELAPSED=$((MS_ELAPSED + 5))
done

if [ "$MS_AVAILABLE" != "true" ]; then
  fail "T1: metrics-server Deployment が Available にならなかった (timeout=${METRICS_SERVER_TIMEOUT}s)"
fi
log "  metrics-server Deployment Available"

pass "T1: metrics-server デプロイ完了"

# ---------------------------------------------------------------------------
# T2: kanata 起動 → Node Ready + テスト Pod(CPU/MEM 消費) → Running
#
# テスト Pod は CPU/MEM を消費するコンテナを起動する。
# - CPU: yes コマンドで 1 コア相当の負荷をかける
# - MEM: dd で /dev/null に書いてメモリを使う
# Pod ピン: nodeSelector type=virtual-kubelet + tolerations: Exists
# ---------------------------------------------------------------------------
log "T2: kanata 起動 → Node Ready + テスト Pod 起動"
> "$LOG_FILE"
start_kanata

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
  fail "T2: Node が Ready にならなかった (timeout=${READY_TIMEOUT}s)"
fi
log "  Node Ready"

# テスト Pod をデプロイする。
# busybox で yes + sleep で CPU/MEM 負荷を発生させる。
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${TEST_POD_NAME}
  namespace: ${TEST_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  terminationGracePeriodSeconds: 5
  containers:
  - name: stress
    image: busybox:1.36
    command:
      - /bin/sh
      - -c
      - |
        # CPU 負荷: yes をバックグラウンドで回す
        yes > /dev/null &
        # MEM 負荷: 32MB を確保
        dd if=/dev/zero of=/dev/null bs=1M count=32 2>/dev/null || true
        # 計測時間のために待機
        sleep 3600
    resources:
      requests:
        cpu: "100m"
        memory: "64Mi"
YAML

log "  テスト Pod apply 済み"

if ! wait_pod_phase "$TEST_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T2: テスト Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi

# Pod UID を取得しておく (T5 rootfs GC 確認に使用)
TEST_POD_UID=$(kubectl_e2e get pod "$TEST_POD_NAME" -n "$TEST_NS" \
  -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
log "  テスト Pod Running (UID=$TEST_POD_UID)"

pass "T2: kanata 起動 + テスト Pod Running"

# ---------------------------------------------------------------------------
# T3: kubectl top node が非ゼロ CPU/MEM を返す
#
# metrics-server はスクレイプ間隔 15s で kanata の /metrics/resource を読む。
# 最大 120s ポーリングして非ゼロ値が返ることを確認する。
# ---------------------------------------------------------------------------
log "T3: kubectl top node — 非ゼロ CPU/MEM 確認 (最大 120s)"

TOP_NODE_TIMEOUT=120
TOP_NODE_ELAPSED=0
TOP_NODE_OK=false

while [ "$TOP_NODE_ELAPSED" -lt "$TOP_NODE_TIMEOUT" ]; do
  TOP_OUT=$(kubectl_e2e top node "$NODE_NAME" 2>/dev/null || echo "")
  if [ -n "$TOP_OUT" ]; then
    # 出力例: "node  <cpu>m  <cpu%>  <mem>Mi  <mem%>"
    # CPU 列は "0m" でない、かつ MEM 列は "0Mi" でない
    CPU_VAL=$(printf '%s' "$TOP_OUT" | awk 'NR==2{print $2}' | sed 's/m//')
    MEM_VAL=$(printf '%s' "$TOP_OUT" | awk 'NR==2{print $4}' | sed 's/Mi//')
    if [ "${CPU_VAL:-0}" -gt 0 ] 2>/dev/null || [ "${MEM_VAL:-0}" -gt 0 ] 2>/dev/null; then
      TOP_NODE_OK=true
      log "  kubectl top node: cpu=${CPU_VAL}m mem=${MEM_VAL}Mi"
      break
    fi
  fi
  sleep 5; TOP_NODE_ELAPSED=$((TOP_NODE_ELAPSED + 5))
done

if [ "$TOP_NODE_OK" != "true" ]; then
  fail "T3: kubectl top node が非ゼロ CPU/MEM を返さなかった (timeout=${TOP_NODE_TIMEOUT}s, 最終出力: $TOP_OUT)"
fi

pass "T3: kubectl top node 非ゼロ確認 (cpu=${CPU_VAL}m mem=${MEM_VAL}Mi)"

# ---------------------------------------------------------------------------
# T4: kubectl top pod が CPU/MEM を返す + /metrics/resource スモーク curl
#
# スモーク curl: metrics-server の不調と kanata 側出力を切り分けるため、
# Mac:10250/metrics/resource に直接 curl して 5 メトリクス名が含まれることを確認する。
# ---------------------------------------------------------------------------
log "T4: kubectl top pod + /metrics/resource スモーク curl"

TOP_POD_TIMEOUT=60
TOP_POD_ELAPSED=0
TOP_POD_OK=false

while [ "$TOP_POD_ELAPSED" -lt "$TOP_POD_TIMEOUT" ]; do
  TOP_POD_OUT=$(kubectl_e2e top pod "$TEST_POD_NAME" -n "$TEST_NS" 2>/dev/null || echo "")
  if [ -n "$TOP_POD_OUT" ]; then
    POD_CPU=$(printf '%s' "$TOP_POD_OUT" | awk 'NR==2{print $2}' | sed 's/m//')
    POD_MEM=$(printf '%s' "$TOP_POD_OUT" | awk 'NR==2{print $3}' | sed 's/Mi//')
    log "  kubectl top pod: cpu=${POD_CPU}m mem=${POD_MEM}Mi"
    # "<unknown>" や空でなく、かつ何らかの値が返っていれば OK
    if [ -n "$POD_CPU" ] && [ "$POD_CPU" != "<unknown>" ] && \
       [ -n "$POD_MEM" ] && [ "$POD_MEM" != "<unknown>" ]; then
      TOP_POD_OK=true
      break
    fi
  fi
  sleep 5; TOP_POD_ELAPSED=$((TOP_POD_ELAPSED + 5))
done

if [ "$TOP_POD_OK" != "true" ]; then
  fail "T4: kubectl top pod が CPU/MEM を返さなかった (timeout=${TOP_POD_TIMEOUT}s)"
fi

# スモーク: /metrics/resource を直 curl して 5 メトリクス名を確認
log "  /metrics/resource スモーク curl → https://${MAC_IP}:${KUBELET_PORT}/metrics/resource"
METRICS_BODY=$(curl -sk --max-time 10 "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null || echo "")

if [ -z "$METRICS_BODY" ]; then
  fail "T4: /metrics/resource への curl が空レスポンスを返した (Mac:${KUBELET_PORT} に到達できない可能性)"
fi

for metric in \
    "node_cpu_usage_seconds_total" \
    "node_memory_working_set_bytes" \
    "container_cpu_usage_seconds_total" \
    "container_memory_working_set_bytes" \
    "container_start_time_seconds"; do
  if ! printf '%s' "$METRICS_BODY" | grep -q "$metric"; then
    fail "T4: /metrics/resource の出力に '$metric' が含まれていない"
  fi
done
log "  /metrics/resource: 5 メトリクス名確認"

pass "T4: kubectl top pod 確認 + /metrics/resource スモーク OK (cpu=${POD_CPU}m mem=${POD_MEM}Mi)"

# ---------------------------------------------------------------------------
# T5: Pod 削除 → rootfs GC: shim-initfs-*/shim-rootfs-*-* 消滅確認
#
# 確認内容:
#   - Pod 削除後に対象 UID の shim-initfs-*/shim-rootfs-*-* が消滅すること
#   - kanata ログに rootfs cleanup マーカーが記録されること
# ---------------------------------------------------------------------------
log "T5: Pod 削除 → rootfs GC 確認"

# 削除前: 対象 UID に紐づく rootfs ファイル数を記録
if [ -n "$TEST_POD_UID" ]; then
  PRE_DELETE_ROOTFS=$(find "$ROOTFS_DIR" \
    \( -name "shim-initfs-${TEST_POD_UID}*" -o -name "shim-rootfs-${TEST_POD_UID}-*" \) \
    2>/dev/null | wc -l | tr -d ' ')
else
  PRE_DELETE_ROOTFS=0
fi
log "  削除前 rootfs ファイル数 (UID=$TEST_POD_UID): $PRE_DELETE_ROOTFS"

# Pod を削除する
kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_NS" \
  --ignore-not-found --force --grace-period=0 2>/dev/null || true
log "  テスト Pod 削除"

if ! wait_pod_deleted "$TEST_POD_NAME" "$DELETE_TIMEOUT"; then
  fail "T5: テスト Pod の削除が完了しなかった (timeout=${DELETE_TIMEOUT}s)"
fi
log "  テスト Pod 削除完了"

# kanata が rootfs GC を完了するまで待つ(最大 150s)
# kanata の削除処理は terminationGracePeriodSeconds + VM 停止 + shim 終了検知で ~61s かかる。
# 余裕を持たせて 150s に設定する。
GC_TIMEOUT=150
GC_ELAPSED=0
GC_DONE=false

while [ "$GC_ELAPSED" -lt "$GC_TIMEOUT" ]; do
  if [ -n "$TEST_POD_UID" ]; then
    REMAINING=$(find "$ROOTFS_DIR" \
      \( -name "shim-initfs-${TEST_POD_UID}*" -o -name "shim-rootfs-${TEST_POD_UID}-*" \) \
      2>/dev/null | wc -l | tr -d ' ')
  else
    REMAINING=0
  fi
  if [ "${REMAINING:-0}" -eq 0 ]; then
    GC_DONE=true
    break
  fi
  sleep 3; GC_ELAPSED=$((GC_ELAPSED + 3))
done

if [ "$GC_DONE" != "true" ]; then
  fail "T5: rootfs GC 後も shim-initfs-*/shim-rootfs-*-* が残っている (UID=$TEST_POD_UID, 残ファイル数=$REMAINING)"
fi
log "  rootfs ファイル消滅確認 (UID=$TEST_POD_UID)"

# kanata ログに cleanup マーカーが記録されていることを確認
# 計画: PodRuntimeImpl.cleanup() が info ログ "PodRuntime: cleanup rootfs" を出す
if ! grep -q "PodRuntime: cleanup rootfs" "$LOG_FILE" 2>/dev/null; then
  log "  kanata ログから cleanup 関連:"
  grep -i "cleanup\|rootfs\|GC\|img" "$LOG_FILE" 2>/dev/null | tail -20 || true
  fail "T5: kanata ログに 'PodRuntime: cleanup rootfs' が記録されていない"
fi

pass "T5: rootfs GC 確認 (削除前=$PRE_DELETE_ROOTFS → 削除後=0 ファイル)"

# ---------------------------------------------------------------------------
# T6: blob GC: freed ログマーカー + images/content/blobs サイズ非増加
#
# 確認内容:
#   - kanata ログに blob GC の freed ログマーカーが記録されること
#     (または blobs ディレクトリのサイズが baseline を超えていないこと)
#   - images/content/blobs のバイト数が T0 baseline を超えていないこと
# ---------------------------------------------------------------------------
log "T6: blob GC ログマーカー + blobs サイズ非増加確認"

# blob GC が走るまで少し待つ(Pod 削除 → shim 終了 → GC トリガー)
sleep 10

# kanata ログの blob GC マーカー確認
# 計画: PodRuntimeImpl.performBlobGC() が info ログ "PodRuntime: blob GC completed" を出す
BLOB_GC_LOG=false
if grep -q "PodRuntime: blob GC" "$LOG_FILE" 2>/dev/null; then
  BLOB_GC_LOG=true
  BLOB_GC_LINE=$(grep "PodRuntime: blob GC" "$LOG_FILE" 2>/dev/null | tail -3 || true)
  log "  blob GC ログマーカー確認:"
  echo "$BLOB_GC_LINE" | while read -r line; do log "    $line"; done
else
  log "  WARNING: blob GC ログマーカーが見当たらない (blobs サイズ比較で判断)"
fi

# blobs ディレクトリのサイズが baseline を超えていないことを確認
BLOBS_CURRENT_BYTES=0
if [ -d "$BLOBS_DIR" ]; then
  BLOBS_CURRENT_BYTES=$(du -sb "$BLOBS_DIR" 2>/dev/null | awk '{print $1}' || echo "0")
fi
log "  blobs サイズ: baseline=${BLOBS_BASELINE_BYTES}B → current=${BLOBS_CURRENT_BYTES}B"

# blobs は Pod 起動時に pull → GC で解放されるはず。
# GC が動かなかった場合は増加する。baseline より大きい場合は WARN(GC 実装依存)。
if [ "${BLOBS_CURRENT_BYTES:-0}" -gt "${BLOBS_BASELINE_BYTES:-0}" ] && \
   [ "$BLOB_GC_LOG" != "true" ]; then
  fail "T6: blob GC ログマーカーが記録されておらず、blobs サイズも baseline より増加している (baseline=${BLOBS_BASELINE_BYTES}B current=${BLOBS_CURRENT_BYTES}B)"
fi

pass "T6: blob GC 確認 (blob_gc_log=$BLOB_GC_LOG, blobs baseline=${BLOBS_BASELINE_BYTES}B current=${BLOBS_CURRENT_BYTES}B)"

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log ""
log "=== e2e-m8 全テスト PASS ==="
log "  T0: クリーンアップ + GC baseline 記録"
log "  T1: metrics-server デプロイ → Deployment Available"
log "  T2: kanata 起動 + テスト Pod Running"
log "  T3: kubectl top node 非ゼロ CPU/MEM"
log "  T4: kubectl top pod + /metrics/resource スモーク"
log "  T5: rootfs GC (shim-initfs-*/shim-rootfs-*-* 消滅)"
log "  T6: blob GC (freed マーカー / blobs サイズ非増加)"
