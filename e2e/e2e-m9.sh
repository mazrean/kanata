#!/usr/bin/env bash
# e2e-m9.sh — M9 受け入れテスト: launchd 常駐化 + token 認可
#
# 検証シナリオ:
#   T0:  クリーンアップ + make kanata-install (launchd)
#   T1:  launchd 起動 → Node Ready + /tmp/kanata.log 出力確認
#   T2:  token 認可テスト (--auth-mode enforce):
#          正当 token → /metrics/resource 200
#          token なし → 401
#          不正 token → 401
#          healthz は token なしで 200 (anonymous 維持)
#   T3:  metrics-server 回帰 (enforce モードで top node 非ゼロ)
#   Tn:  クリーンアップ (make kanata-uninstall + cleanup_node)
#
# 前提:
#   - make build 済み
#   - make kanata-install が利用可能 (vm-track F1 成果物)
#   - kanata-netd が起動中
#   - kind クラスタ kind-kanata-dev が起動中
#   - Node.status.addresses に Mac 実 IP (InternalIP) が含まれること
#
# 環境変数:
#   KANATA_BIN / SHIM_BIN / KERNEL_PATH / NAT_KERNEL_PATH / ARTIFACTS_DIR / RUN_DIR
#   POD_SUBNET / NETD_SERVICE / KUBE_CONTEXT / KUBELET_PORT
#   READY_TIMEOUT / TEST_NS / METRICS_SERVER_TIMEOUT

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
TEST_NS="${TEST_NS:-default}"
METRICS_SERVER_TIMEOUT="${METRICS_SERVER_TIMEOUT:-300}"

LAUNCHD_LABEL="io.kanata.kanata"
LAUNCHD_LOG="/tmp/kanata.log"
LOG_FILE="/tmp/kanata-e2e-m9.log"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
MAC_IP="${MAC_IP:-}"
KANATA_PID=""

METRICS_SERVER_NS="kube-system"
METRICS_SERVER_DEPLOY="metrics-server"
# token 認可テスト用 SA
TOKEN_SA_NAME="e2e-m9-token-test"
TOKEN_CLUSTERROLE_NAME="e2e-m9-token-test"
# T3 metrics-server 回帰用 stress Pod
STRESS_POD_NAME="e2e-m9-stress"
POD_TIMEOUT="${POD_TIMEOUT:-300}"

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
  tail -300 "$LAUNCHD_LOG" 2>/dev/null || tail -300 "$LOG_FILE" 2>/dev/null || echo "(ログなし)"
  echo ""
  echo "--- launchd サービス状態 ---"
  launchctl print "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null || echo "(launchd サービスなし)"
  echo ""
  echo "--- shim プロセス ---"
  pgrep -la kanata-pod-shim 2>/dev/null || echo "(shim プロセスなし)"
  echo ""
  echo "--- run-dir 内容 ---"
  ls -la "$RUN_DIR" 2>/dev/null || echo "($RUN_DIR なし)"
  echo ""
  echo "--- Pod 状態 ---"
  kubectl_e2e get pod -n "$TEST_NS" -o wide 2>/dev/null || echo "(取得失敗)"
  echo ""
  echo "--- metrics-server ログ ---"
  kubectl_e2e logs -n "$METRICS_SERVER_NS" \
    -l app.kubernetes.io/name=metrics-server --tail=50 2>/dev/null || echo "(取得失敗)"
  echo ""
  echo "--- kubectl top node ---"
  kubectl_e2e top node "$NODE_NAME" 2>/dev/null || echo "(top node 失敗)"
  echo ""
  echo "--- /metrics/resource 直 curl (token なし) ---"
  if [ -n "$MAC_IP" ]; then
    curl -sk --max-time 5 "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null | head -10 || echo "(curl 失敗)"
  else
    echo "(MAC_IP 未設定)"
  fi
  echo "=== 診断情報 終 ==="
}

# launchd 経由で起動している kanata を停止する。
stop_kanata_launchd() {
  if launchctl list "$LAUNCHD_LABEL" >/dev/null 2>&1; then
    log "  launchd kanata を bootout: $LAUNCHD_LABEL"
    launchctl bootout "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null || true
    sleep 2
  fi
}

# 直接起動している kanata を停止する。
stop_kanata_direct() {
  if [ -n "$KANATA_PID" ] && kill -0 "$KANATA_PID" 2>/dev/null; then
    log "  kanata (PID=$KANATA_PID) 停止"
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

cleanup_orphan_shims() {
  pkill -f kanata-pod-shim 2>/dev/null || true
  sleep 1
}

cleanup_node() {
  log "既存 Node / Lease を削除"
  kubectl_e2e delete node "$NODE_NAME" --ignore-not-found --force --grace-period=0 2>/dev/null || true
  kubectl_e2e delete lease "$NODE_NAME" -n kube-node-lease --ignore-not-found 2>/dev/null || true
  sleep 2
}

cleanup_token_resources() {
  kubectl_e2e delete sa "$TOKEN_SA_NAME" -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
  kubectl_e2e delete clusterrole "$TOKEN_CLUSTERROLE_NAME" --ignore-not-found 2>/dev/null || true
  kubectl_e2e delete clusterrolebinding "$TOKEN_CLUSTERROLE_NAME" --ignore-not-found 2>/dev/null || true
}

cleanup_resources() {
  kubectl_e2e delete pod "$STRESS_POD_NAME" -n "$TEST_NS" \
    --ignore-not-found --force --grace-period=0 2>/dev/null || true
}

# --auth-mode enforce で kanata を直接起動する。
start_kanata_enforce() {
  log "kanata 起動 (--auth-mode enforce): $KANATA_BIN"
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
    --auth-mode       enforce \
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

# Mac の実 IP を自動取得する (en0 → en1 → fallback)。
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
trap 'stop_kanata_direct; stop_kanata_launchd; cleanup_orphan_shims; cleanup_resources; cleanup_token_resources; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m9 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "ARTIFACTS_DIR=$ARTIFACTS_DIR"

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
# T0: クリーンアップ + make kanata-install (launchd 常駐化)
#
# 確認内容:
#   - 既存の kanata (launchd/直接起動) を停止
#   - make kanata-install で launchd user agent を登録
# ---------------------------------------------------------------------------
log "T0: クリーンアップ + launchd インストール"
stop_kanata_direct
stop_kanata_launchd
cleanup_orphan_shims
cleanup_token_resources

if [ -d "$RUN_DIR" ]; then
  rm -f "$RUN_DIR"/*.meta "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock \
         "$RUN_DIR"/*.ready "$RUN_DIR"/*.exit 2>/dev/null || true
  log "  run-dir stale files cleared: $RUN_DIR"
fi

cleanup_node

# launchd インストール: Makefile の kanata-install ターゲットを使う (vm-track F1 成果物)
log "  make kanata-install 実行"
make -C "$REPO_ROOT" kanata-install \
  || { echo "ERROR: make kanata-install が失敗しました"; exit 1; }

pass "T0: クリーンアップ + launchd インストール完了"

# ---------------------------------------------------------------------------
# T1: launchd 起動 → Node Ready + /tmp/kanata.log 出力確認
#
# 確認内容:
#   - launchctl print で pid フィールドが非ゼロ (running)
#   - Node が Ready になること
#   - /tmp/kanata.log に出力があること
# ---------------------------------------------------------------------------
log "T1: launchd 起動 → Node Ready 確認"

# launchd が起動完了するまで少し待つ
sleep 3

# launchd サービスが running になっているか確認する
LAUNCHD_RUNNING=false
for _ in $(seq 1 20); do
  if launchctl print "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null | grep -qE 'state = running'; then
    LAUNCHD_RUNNING=true
    break
  fi
  sleep 2
done

if [ "$LAUNCHD_RUNNING" != "true" ]; then
  log "  launchctl print 出力:"
  launchctl print "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null || echo "(取得失敗)"
  fail "T1: launchd サービス $LAUNCHD_LABEL が running にならなかった"
fi
log "  launchd サービス: running"

# Node Ready を待つ
if ! wait_node_ready "True" "$READY_TIMEOUT"; then
  fail "T1: Node が Ready にならなかった (timeout=${READY_TIMEOUT}s)"
fi
log "  Node Ready"

# /tmp/kanata.log に出力があることを確認する
if [ ! -s "$LAUNCHD_LOG" ]; then
  fail "T1: $LAUNCHD_LOG が空 (launchd 経由の標準出力がリダイレクトされていない)"
fi
log "  $LAUNCHD_LOG 出力確認 OK"

pass "T1: launchd 起動 + Node Ready + ログ出力確認"

# ---------------------------------------------------------------------------
# T2: token 認可テスト (--auth-mode enforce)
#
# 確認内容:
#   a. /healthz は token なしで 200 (anonymous 維持)
#   b. /metrics/resource は token なしで 401
#   c. /metrics/resource は不正 token で 401 ("Bearer invalid")
#   d. /metrics/resource は正当 token で 200
#
# 手順:
#   1. launchd kanata を停止
#   2. kanata を --auth-mode enforce で直接起動
#   3. token テスト用 SA を作成 + RBAC (nodes/metrics get)
#   4. kubectl create token で SA token を取得
#   5. curl で 4 パターンを検証
# ---------------------------------------------------------------------------
log "T2: token 認可テスト"

# launchd kanata を停止して直接起動に切り替える
log "  launchd kanata を停止して enforce モードで直接起動"
stop_kanata_launchd
cleanup_orphan_shims
sleep 2

# Node/Lease を削除して再登録させる
cleanup_node

> "$LOG_FILE"
start_kanata_enforce

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
  fail "T2: enforce モード kanata の Node Ready タイムアウト (${READY_TIMEOUT}s)"
fi
log "  enforce モード kanata: Node Ready"

# token テスト用 SA + ClusterRole (nodes/metrics get) + Binding を作成する
log "  token テスト用 SA + RBAC 作成"
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${TOKEN_SA_NAME}
  namespace: ${TEST_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${TOKEN_CLUSTERROLE_NAME}
rules:
- apiGroups: [""]
  resources: ["nodes/metrics"]
  verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${TOKEN_CLUSTERROLE_NAME}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${TOKEN_CLUSTERROLE_NAME}
subjects:
- kind: ServiceAccount
  name: ${TOKEN_SA_NAME}
  namespace: ${TEST_NS}
YAML

# SA token を取得する (有効期限 600s)
log "  SA token 取得: $TOKEN_SA_NAME"
VALID_TOKEN=$(kubectl_e2e create token "$TOKEN_SA_NAME" \
  -n "$TEST_NS" --duration=600s 2>/dev/null || echo "")
if [ -z "$VALID_TOKEN" ]; then
  fail "T2: kubectl create token が失敗した (SA=$TOKEN_SA_NAME)"
fi
log "  token 取得済み (長さ: ${#VALID_TOKEN})"

# a. /healthz: token なしで 200 (anonymous 維持)
log "  a. /healthz: token なし → 200 期待 (anonymous)"
HEALTHZ_STATUS=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
  "https://${MAC_IP}:${KUBELET_PORT}/healthz" 2>/dev/null || echo "000")
if [ "$HEALTHZ_STATUS" != "200" ]; then
  fail "T2a: /healthz が token なしで $HEALTHZ_STATUS を返した (200 期待)"
fi
log "  /healthz token なし: $HEALTHZ_STATUS (PASS)"

# b. /metrics/resource: token なしで 401
log "  b. /metrics/resource: token なし → 401 期待"
METRICS_NOTOKEN_STATUS=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
  "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null || echo "000")
if [ "$METRICS_NOTOKEN_STATUS" != "401" ]; then
  fail "T2b: /metrics/resource が token なしで $METRICS_NOTOKEN_STATUS を返した (401 期待)"
fi
log "  /metrics/resource token なし: $METRICS_NOTOKEN_STATUS (PASS)"

# c. /metrics/resource: 不正 token で 401
log "  c. /metrics/resource: 不正 token → 401 期待"
METRICS_BADTOKEN_STATUS=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
  -H "Authorization: Bearer invalid-token-xyz" \
  "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null || echo "000")
if [ "$METRICS_BADTOKEN_STATUS" != "401" ]; then
  fail "T2c: /metrics/resource が不正 token で $METRICS_BADTOKEN_STATUS を返した (401 期待)"
fi
log "  /metrics/resource 不正 token: $METRICS_BADTOKEN_STATUS (PASS)"

# d. /metrics/resource: 正当 token で 200
log "  d. /metrics/resource: 正当 token → 200 期待"
METRICS_VALID_STATUS=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
  -H "Authorization: Bearer $VALID_TOKEN" \
  "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null || echo "000")
if [ "$METRICS_VALID_STATUS" != "200" ]; then
  fail "T2d: /metrics/resource が正当 token で $METRICS_VALID_STATUS を返した (200 期待)"
fi
log "  /metrics/resource 正当 token: $METRICS_VALID_STATUS (PASS)"

pass "T2: token 認可確認 (healthz=200/notoken=401/badtoken=401/validtoken=200)"

# ---------------------------------------------------------------------------
# T3: metrics-server 回帰 (enforce モードで top node 非ゼロ)
#
# 確認内容:
#   - enforce モードの kanata で metrics-server が top node 非ゼロを返すこと
#   - metrics-server は SA token を自動付与するので TokenReview で通過する
#
# 前提: T1 で metrics-server が Available 済み (e2e-m8 で既デプロイなら再利用)
# ---------------------------------------------------------------------------
log "T3: metrics-server 回帰 (enforce モードで kubectl top node 非ゼロ確認)"

# metrics-server が Available か確認し、未デプロイなら T1 相当の deploy を行う
MS_AVAILABLE=$(kubectl_e2e get deployment "$METRICS_SERVER_DEPLOY" \
  -n "$METRICS_SERVER_NS" \
  -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "0")

if [ "${MS_AVAILABLE:-0}" -lt 1 ]; then
  log "  metrics-server 未デプロイ — インラインで apply"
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

  # Available になるまで待つ
  MS_ELAPSED=0
  MS_DEPLOYED=false
  while [ "$MS_ELAPSED" -lt "$METRICS_SERVER_TIMEOUT" ]; do
    AVAILABLE=$(kubectl_e2e get deployment "$METRICS_SERVER_DEPLOY" \
      -n "$METRICS_SERVER_NS" \
      -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "0")
    if [ "${AVAILABLE:-0}" -ge 1 ]; then
      MS_DEPLOYED=true
      break
    fi
    sleep 5; MS_ELAPSED=$((MS_ELAPSED + 5))
  done
  if [ "$MS_DEPLOYED" != "true" ]; then
    fail "T3: metrics-server Deployment が Available にならなかった (timeout=${METRICS_SERVER_TIMEOUT}s)"
  fi
  log "  metrics-server Deployment Available"
fi

# stress Pod を起動して CPU/MEM 負荷を発生させる。
# collectMetrics は「isAlive のコンテナのみ」集計するため、Pod が無いと node メトリクスが 0 になる。
log "  stress Pod 起動 (CPU/MEM 負荷用)"
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${STRESS_POD_NAME}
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
        yes > /dev/null &
        sleep 3600
    resources:
      requests:
        cpu: "100m"
        memory: "64Mi"
YAML

if ! wait_pod_phase "$STRESS_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T3: stress Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
log "  stress Pod Running"

# kubectl top node で非ゼロ値が返るまで待つ (最大 120s)
TOP_TIMEOUT=120
TOP_ELAPSED=0
TOP_OK=false

while [ "$TOP_ELAPSED" -lt "$TOP_TIMEOUT" ]; do
  TOP_OUT=$(kubectl_e2e top node "$NODE_NAME" 2>/dev/null || echo "")
  if [ -n "$TOP_OUT" ]; then
    CPU_VAL=$(printf '%s' "$TOP_OUT" | awk 'NR==2{print $2}' | sed 's/m//')
    MEM_VAL=$(printf '%s' "$TOP_OUT" | awk 'NR==2{print $4}' | sed 's/Mi//')
    if [ "${CPU_VAL:-0}" -gt 0 ] 2>/dev/null || [ "${MEM_VAL:-0}" -gt 0 ] 2>/dev/null; then
      TOP_OK=true
      log "  kubectl top node: cpu=${CPU_VAL}m mem=${MEM_VAL}Mi"
      break
    fi
  fi
  sleep 5; TOP_ELAPSED=$((TOP_ELAPSED + 5))
done

if [ "$TOP_OK" != "true" ]; then
  fail "T3: enforce モードで kubectl top node が非ゼロ CPU/MEM を返さなかった (timeout=${TOP_TIMEOUT}s)"
fi

pass "T3: enforce モード metrics-server 回帰確認 (cpu=${CPU_VAL}m mem=${MEM_VAL}Mi)"

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log ""
log "=== e2e-m9 全テスト PASS ==="
log "  T0: クリーンアップ + launchd インストール (make kanata-install)"
log "  T1: launchd 起動 + Node Ready + /tmp/kanata.log 出力確認"
log "  T2: token 認可 (healthz=200/notoken=401/badtoken=401/validtoken=200)"
log "  T3: enforce モード metrics-server 回帰 (stress Pod + top node 非ゼロ)"
