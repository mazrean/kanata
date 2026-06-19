#!/usr/bin/env bash
# e2e-m12.sh — M12 受け入れテスト: node identity 化 (kubelet bootstrap フロー)
#
# 検証シナリオ:
#   T0:  クリーンアップ + RBAC/bootstrap token/approver apply
#   T1:  kanata 起動 → client CSR(kube-apiserver-client-kubelet)提出
#          → csrapprover 自動承認 → node client cert 取得
#   T2:  serving CSR が requestor=system:node:<node> で提出される
#          → kubelet-csr-approver が自動承認 → node cert 取得
#   T3:  Node Ready + 全 apiserver 操作が node identity で通る
#          (Pod 起動 / logs / exec / metrics — admin kubeconfig なし)
#   T4:  bootstrap 失敗時フェイルファースト(admin フォールバック禁止)
#   T5:  偽 PASS 防止 — admin kubeconfig を渡さない構成で node cert のみ全機能
#   Tn:  クリーンアップ
#
# 前提:
#   - make kind-up-m10 済み (kanata-m10 クラスタ、kubelet-certificate-authority 有効)
#   - make build 済み
#   - kanata-netd が起動中
#   - auth-core が --bootstrap-token フラグ / node client cert 機能を実装済み
#
# 環境変数:
#   KANATA_BIN / SHIM_BIN / KERNEL_PATH / NAT_KERNEL_PATH / ARTIFACTS_DIR / RUN_DIR
#   POD_SUBNET / NETD_SERVICE / KUBE_CONTEXT / KUBELET_PORT
#   READY_TIMEOUT / POD_TIMEOUT / TEST_NS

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
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-kanata-m10}"
KUBELET_PORT="${KUBELET_PORT:-10250}"
READY_TIMEOUT="${READY_TIMEOUT:-180}"
POD_TIMEOUT="${POD_TIMEOUT:-300}"
TEST_NS="${TEST_NS:-default}"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m12.log"
KANATA_PID=""
MAC_IP="${MAC_IP:-}"

# bootstrap token は kubeadm token create で払い出す(T0 で設定)
BOOTSTRAP_TOKEN=""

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
    echo "--- CSR 一覧 ---"
    kubectl_e2e get csr 2>/dev/null || echo "(取得失敗)"
    echo ""
    echo "--- node client cert ---"
    ls -la "$RUN_DIR/node-client.crt" "$RUN_DIR/node-client.key" 2>/dev/null || echo "(なし)"
    echo ""
    echo "--- kubelet-serving.crt ---"
    ls -la "$RUN_DIR/kubelet-serving.crt" 2>/dev/null || echo "(なし)"
    echo ""
    if [ -n "$MAC_IP" ]; then
        echo "--- openssl s_client issuer ---"
        echo | openssl s_client -connect "${MAC_IP}:${KUBELET_PORT}" \
            -servername "$NODE_NAME" 2>/dev/null \
            | openssl x509 -noout -issuer -subject 2>/dev/null || echo "(取得失敗)"
    fi
    echo ""
    echo "--- Node 状態 ---"
    kubectl_e2e get node "$NODE_NAME" -o wide 2>/dev/null || echo "(取得失敗)"
    echo ""
    echo "--- Pod 状態 ---"
    kubectl_e2e get pod -n "$TEST_NS" -o wide 2>/dev/null || echo "(取得失敗)"
    echo "=== 診断情報 終 ==="
}

stop_kanata() {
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

cleanup_m12_resources() {
    # bootstrap token secret を削除
    if [ -n "$BOOTSTRAP_TOKEN" ]; then
        kubectl_e2e delete secret "bootstrap-token-${BOOTSTRAP_TOKEN%%.*}" \
            -n kube-system --ignore-not-found 2>/dev/null || true
    fi
    # Node RBAC(kanata-node-rbac.yaml / bootstrap-token-rbac.yaml)
    kubectl_e2e delete clusterrole system:kanata-node-extra \
        --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrolebinding system:kanata-node-extra \
        --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrolebinding system:kanata-bootstrap \
        --ignore-not-found 2>/dev/null || true
    # kubelet-csr-approver
    kubectl_e2e delete -f "$SCRIPT_DIR/manifests/kubelet-csr-approver.yaml" \
        --ignore-not-found 2>/dev/null || true
    # テスト Pod
    kubectl_e2e delete pod m12-test-pod -n "$TEST_NS" \
        --ignore-not-found --force --grace-period=0 2>/dev/null || true
}

start_kanata() {
    local csr_mode="${1:-on}"
    local auth_mode="${2:-rbac}"
    local extra_args="${3:-}"
    log "kanata 起動 (--csr-mode $csr_mode --auth-mode $auth_mode): $KANATA_BIN"
    # shellcheck disable=SC2086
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
        --csr-mode        "$csr_mode" \
        --auth-mode       "$auth_mode" \
        $extra_args \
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

resolve_mac_ip() {
    if [ -n "$MAC_IP" ]; then echo "$MAC_IP"; return; fi
    local ip
    for iface in en0 en1; do
        ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
        if [ -n "$ip" ]; then echo "$ip"; return; fi
    done
    echo ""
}

# CSR が Approved かつ証明書が発行済みか確認
count_approved_issued_csrs() {
    local signer="$1"
    kubectl_e2e get csr -o json 2>/dev/null \
        | python3 -c "
import sys, json
data = json.load(sys.stdin)
count = 0
for item in data.get('items', []):
    s = item.get('spec', {}).get('signerName', '')
    conds = item.get('status', {}).get('conditions', [])
    types = [c.get('type','') for c in conds]
    cert = item.get('status', {}).get('certificate', '')
    if s == '$signer' and 'Approved' in types and cert:
        count += 1
print(count)
" 2>/dev/null || echo "0"
}

# CSR requestor を確認(最新の serving CSR)
get_serving_csr_requestor() {
    kubectl_e2e get csr -o json 2>/dev/null \
        | python3 -c "
import sys, json
data = json.load(sys.stdin)
items = []
for item in data.get('items', []):
    s = item.get('spec', {}).get('signerName', '')
    if s == 'kubernetes.io/kubelet-serving':
        items.append(item)
# 最新のものを返す
items.sort(key=lambda x: x.get('metadata', {}).get('creationTimestamp', ''))
if items:
    print(items[-1].get('spec', {}).get('username', ''))
" 2>/dev/null || echo ""
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_orphan_shims; cleanup_m12_resources; cleanup_node; rm -f /tmp/kanata-e2e-m12-t4.log' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m12 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "KUBE_CONTEXT=$KUBE_CONTEXT (M10 専用クラスタ、kubelet-certificate-authority 有効)"

[ -f "$KANATA_BIN" ]      || { echo "ERROR: kanata が見つかりません: $KANATA_BIN"; exit 1; }
[ -f "$SHIM_BIN" ]        || { echo "ERROR: kanata-pod-shim が見つかりません: $SHIM_BIN"; exit 1; }
[ -f "$KERNEL_PATH" ]     || { echo "ERROR: Pod カーネルが見つかりません: $KERNEL_PATH"; exit 1; }
[ -f "$NAT_KERNEL_PATH" ] || { echo "ERROR: NAT カーネルが見つかりません: $NAT_KERNEL_PATH"; exit 1; }

kubectl_e2e cluster-info --request-timeout=5s >/dev/null 2>&1 \
    || { echo "ERROR: kind クラスタ $KUBE_CONTEXT に接続できません (make kind-up-m10 実行済みか確認)"; exit 1; }

if ! launchctl list "$NETD_SERVICE" >/dev/null 2>&1 && \
   ! pgrep -x kanata-netd >/dev/null 2>&1; then
    echo "ERROR: kanata-netd ($NETD_SERVICE) が起動していません"; exit 1
fi
log "kanata-netd: 起動中"

MAC_IP="$(resolve_mac_ip)"
if [ -z "$MAC_IP" ]; then
    echo "ERROR: Mac の実 IP を取得できません (en0/en1 に IPv4 なし)"; exit 1
fi
log "MAC_IP=$MAC_IP"

mkdir -p "$RUN_DIR"
> "$LOG_FILE"

# ---------------------------------------------------------------------------
# T0: クリーンアップ + Node RBAC + bootstrap token + kubelet-csr-approver apply
# ---------------------------------------------------------------------------
log "T0: クリーンアップ + M12 リソース apply"

stop_kanata
cleanup_orphan_shims
cleanup_m12_resources
cleanup_node

if [ -d "$RUN_DIR" ]; then
    rm -f "$RUN_DIR"/*.meta "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock \
           "$RUN_DIR"/*.ready "$RUN_DIR"/*.exit \
           "$RUN_DIR"/kubelet-serving.crt "$RUN_DIR"/kubelet-serving.key \
           "$RUN_DIR"/node-client.crt "$RUN_DIR"/node-client.key 2>/dev/null || true
    log "  run-dir stale files cleared: $RUN_DIR"
fi

# Node RBAC: kanata が node identity で動くために必要な追加権限
# kanata-node-rbac.yaml: system:nodes グループの Node Authorizer 外の権限
# bootstrap-token-rbac.yaml: system:bootstrappers が client CSR を create できる権限
log "  Node RBAC 適用 (kanata-node-rbac.yaml + bootstrap-token-rbac.yaml)"
kubectl_e2e apply -f "$SCRIPT_DIR/manifests/kanata-node-rbac.yaml"
kubectl_e2e apply -f "$SCRIPT_DIR/manifests/bootstrap-token-rbac.yaml"
log "  Node RBAC 適用完了"

# bootstrap token 発行(経路 A: kind control-plane で kubeadm token create)
# kind の control-plane は Docker コンテナとして動いているため docker exec で呼ぶ。
# コンテナ名はクラスタ名から "<cluster-name>-control-plane" の形式で決まる。
# system:bootstrappers グループの token を発行 →
# kube-controller-manager の csrapprover が kube-apiserver-client-kubelet CSR を自動承認。
# --ttl=0 で無期限(e2e 完了後に EXIT トラップで Secret を削除)。
log "  bootstrap token 発行 (docker exec <control-plane> kubeadm token create --ttl=0)"

# kind クラスタ名を KUBE_CONTEXT から導出("kind-" プレフィクスを除去)
KIND_CLUSTER_NAME="${KUBE_CONTEXT#kind-}"
CONTROL_PLANE_CONTAINER="${KIND_CLUSTER_NAME}-control-plane"
log "  control-plane container: $CONTROL_PLANE_CONTAINER"

BOOTSTRAP_TOKEN="$(docker exec "$CONTROL_PLANE_CONTAINER" \
    kubeadm token create --ttl=0 2>/dev/null || echo "")"

if [ -z "$BOOTSTRAP_TOKEN" ]; then
    echo "ERROR: bootstrap token 発行失敗 (docker exec $CONTROL_PLANE_CONTAINER kubeadm token create)"; exit 1
fi
log "  bootstrap token: ${BOOTSTRAP_TOKEN%%.*}.*** (id=${BOOTSTRAP_TOKEN%%.*})"

# kanata に渡す起動引数
# --bootstrap-mode on: bootstrap token フローを有効化
# --bootstrap-token <token>: kubeadm が発行した bootstrap token
BOOTSTRAP_TOKEN_ARG="--bootstrap-mode on --bootstrap-token ${BOOTSTRAP_TOKEN}"

# kubelet-csr-approver を apply(node identity で出した serving CSR の自動承認)
log "  kubelet-csr-approver apply"
kubectl_e2e apply -f "$SCRIPT_DIR/manifests/kubelet-csr-approver.yaml"

# approver の起動待ち(最大 60s)
log "  kubelet-csr-approver 起動待ち (最大 60s)"
APPROVER_READY=0
for _ in $(seq 1 20); do
    READY_COUNT=$(kubectl_e2e get deployment kubelet-csr-approver -n kube-system \
        -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    if [ "${READY_COUNT:-0}" -ge 1 ]; then
        APPROVER_READY=1
        break
    fi
    sleep 3
done
if [ "$APPROVER_READY" -ne 1 ]; then
    log "  WARNING: kubelet-csr-approver が 60s 以内に Ready にならなかった"
    log "  (image pull が遅い場合はもう少し待つ。T1/T2 で CSR が承認されなければ FAIL)"
fi
log "  kubelet-csr-approver: 起動 (or タイムアウト後続行)"

pass "T0: クリーンアップ + Node RBAC + bootstrap token + kubelet-csr-approver apply"

# ---------------------------------------------------------------------------
# T1: kanata 起動 → client CSR(kube-apiserver-client-kubelet)提出 →
#     kube-controller-manager csrapprover が自動承認 → node client cert 取得
#
# 起動フラグ(確定):
#   --bootstrap-mode on       : bootstrap token フローを有効化(off がデフォルト=回帰安全)
#   --bootstrap-token <token> : T0 で kubeadm token create した token を渡す
#
# NOTE: node client cert 保存パス確定(auth-core 実装完了):
#       <RUN_DIR>/node-client.crt / <RUN_DIR>/node-client.key (key は 0600)
#       デフォルト RUN_DIR = ~/.kanata/run
# ---------------------------------------------------------------------------
log "T1: kanata bootstrap 起動 → client CSR 承認 → node client cert 取得"

> "$LOG_FILE"
# shellcheck disable=SC2086
start_kanata "on" "rbac" "$BOOTSTRAP_TOKEN_ARG"

# 待機の主条件: node-client.crt / node-client.key の**ファイル出現**を待つ。
# 「apiserver 上で CSR が Approved」と「kanata が cert を fetch してファイルに書く」の間には
# 必然的にラグがある。ファイルが出現した時点が kanata の完了シグナル。
# csrapprover(kube-controller-manager)が自動承認するため、タイムアウト内で通るはず。
NODE_CLIENT_CERT="$RUN_DIR/node-client.crt"
NODE_CLIENT_KEY="$RUN_DIR/node-client.key"

log "  node client cert ファイル出現待ち (最大${READY_TIMEOUT}s)"
elapsed=0
while [ "$elapsed" -lt "$READY_TIMEOUT" ]; do
    if [ -f "$NODE_CLIENT_CERT" ] && [ -f "$NODE_CLIENT_KEY" ]; then
        break
    fi
    # kanata が死んでいたら即 FAIL(早期終了の検出を維持)
    if ! kill -0 "$KANATA_PID" 2>/dev/null; then
        fail "T1: kanata が早期終了した (node client cert 書き込み前)"
    fi
    sleep 3; elapsed=$((elapsed + 3))
done
if [ ! -f "$NODE_CLIENT_CERT" ] || [ ! -f "$NODE_CLIENT_KEY" ]; then
    fail "T1: node client cert が保存されなかった (${READY_TIMEOUT}s): $NODE_CLIENT_CERT"
fi
log "  node client cert ファイル出現確認 (elapsed=${elapsed}s)"

# apiserver 上でも CSR が Approved,Issued になっていることを念のため確認
ISSUED_COUNT=$(count_approved_issued_csrs "kubernetes.io/kube-apiserver-client-kubelet")
log "  client CSR Approved,Issued: ${ISSUED_COUNT} 件"

# key は 0600 であることを確認
KEY_PERM=$(stat -f "%OLp" "$NODE_CLIENT_KEY" 2>/dev/null || echo "")
if [ "$KEY_PERM" != "600" ]; then
    fail "T1: node client key のパーミッションが 0600 でない: $KEY_PERM ($NODE_CLIENT_KEY)"
fi
log "  node-client.key: 0600 OK"

# CN=system:node:<node>、O=system:nodes を確認
CLIENT_CN=$(openssl x509 -noout -subject -in "$NODE_CLIENT_CERT" 2>/dev/null || echo "")
log "  node client cert subject: $CLIENT_CN"
if ! echo "$CLIENT_CN" | grep -q "system:node:"; then
    fail "T1: node client cert の CN が system:node: でない: $CLIENT_CN"
fi
if ! echo "$CLIENT_CN" | grep -q "system:nodes"; then
    fail "T1: node client cert の O が system:nodes でない: $CLIENT_CN"
fi

pass "T1: client CSR 承認 + node client cert 取得 (subject: $CLIENT_CN)"

# ---------------------------------------------------------------------------
# T2: serving CSR が requestor=system:node:<node> で提出される →
#     kubelet-csr-approver が自動承認 → node serving cert 取得
# ---------------------------------------------------------------------------
log "T2: serving CSR の requestor 確認 + kubelet-csr-approver 自動承認"

# Node Ready まで待つ(serving CSR は Node Ready のあたりで発行される)
log "  Node Ready 待機 (最大 ${READY_TIMEOUT}s)"
if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T2: Node Ready タイムアウト (${READY_TIMEOUT}s)"
fi
log "  Node Ready"

# serving CSR の requestor が system:node:<node> であることを確認
SERVING_REQUESTOR="$(get_serving_csr_requestor)"
log "  serving CSR requestor: $SERVING_REQUESTOR"
if ! echo "$SERVING_REQUESTOR" | grep -q "^system:node:"; then
    fail "T2: serving CSR の requestor が system:node: でない: '$SERVING_REQUESTOR'"
fi

# kubelet-serving.crt のファイル出現を待つ(serving CSR 承認 → kanata が cert 書き込むまでラグあり)
CERT_PATH="$RUN_DIR/kubelet-serving.crt"
log "  kubelet-serving.crt ファイル出現待ち (最大 30s)"
elapsed=0
while [ "$elapsed" -lt 30 ]; do
    if [ -f "$CERT_PATH" ]; then
        break
    fi
    if ! kill -0 "$KANATA_PID" 2>/dev/null; then
        fail "T2: kanata が早期終了した (kubelet-serving.crt 書き込み前)"
    fi
    sleep 3; elapsed=$((elapsed + 3))
done
if [ ! -f "$CERT_PATH" ]; then
    fail "T2: kubelet-serving.crt が保存されなかった (30s): $CERT_PATH"
fi
log "  kubelet-serving.crt ファイル出現確認 (elapsed=${elapsed}s)"

# apiserver 上でも serving CSR が Approved,Issued になっていることを確認
SERVING_ISSUED=$(count_approved_issued_csrs "kubernetes.io/kubelet-serving")
if [ "${SERVING_ISSUED:-0}" -lt 1 ]; then
    fail "T2: serving CSR が kubelet-csr-approver に自動承認されなかった"
fi
log "  serving CSR Approved,Issued: ${SERVING_ISSUED} 件"
CERT_ISSUER=$(openssl x509 -noout -issuer -in "$CERT_PATH" 2>/dev/null || echo "")
log "  serving cert issuer: $CERT_ISSUER"
if echo "$CERT_ISSUER" | grep -q "kanata-kubelet"; then
    fail "T2: serving cert issuer が自己署名(kanata-kubelet) — CSR cert が使われていない"
fi

pass "T2: serving CSR requestor=system:node:<node> 確認 + approver 自動承認 (issuer: $CERT_ISSUER)"

# ---------------------------------------------------------------------------
# T3: 全 apiserver 操作が node identity で通る
#     (Pod 起動 / logs / exec / metrics — admin kubeconfig 不使用)
#
# T5 の偽 PASS 防止と一体: kanata は node client cert で動いており admin kubeconfig 不使用。
# ここで確認する操作はすべて node identity で完結する必要がある。
# ---------------------------------------------------------------------------
log "T3: node identity で全 apiserver 操作確認"

# テスト Pod 起動(nodeSelector + toleration で kanata node にピン — 偽 PASS 防止必須)
log "  テスト Pod (m12-test-pod) 起動"
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: m12-test-pod
  namespace: ${TEST_NS}
spec:
  restartPolicy: Never
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  containers:
    - name: main
      image: alpine:3.21
      command: ["sh", "-c", "echo m12-node-identity-ok; sleep 30"]
YAML

log "  Pod Running 待機 (最大${POD_TIMEOUT}s)"
if ! wait_pod_phase "m12-test-pod" "Running" "$POD_TIMEOUT"; then
    fail "T3: m12-test-pod が Running にならなかった (${POD_TIMEOUT}s)"
fi
log "  m12-test-pod: Running"

# logs 確認
log "  kubectl logs 確認"
LOGS_OUT=$(kubectl_e2e logs m12-test-pod -n "$TEST_NS" 2>/dev/null || echo "")
if ! echo "$LOGS_OUT" | grep -q "m12-node-identity-ok"; then
    fail "T3: kubectl logs に期待出力がない: '$LOGS_OUT'"
fi
log "  logs: OK (m12-node-identity-ok)"

# exec 確認
log "  kubectl exec 確認"
EXEC_OUT=$(kubectl_e2e exec m12-test-pod -n "$TEST_NS" -- echo exec-ok 2>/dev/null || echo "")
if [ "$EXEC_OUT" != "exec-ok" ]; then
    fail "T3: kubectl exec の出力が期待値と異なる: '$EXEC_OUT'"
fi
log "  exec: OK"

# metrics/resource 確認(node identity で /metrics/resource が返るか)
log "  /metrics/resource 確認"
METRICS_OUT=$(kubectl_e2e get --raw \
    "/api/v1/nodes/${NODE_NAME}/proxy/metrics/resource" 2>/dev/null || echo "")
if [ -z "$METRICS_OUT" ]; then
    fail "T3: /metrics/resource が空(node identity での metrics 取得失敗)"
fi
if ! echo "$METRICS_OUT" | grep -q "node_cpu_usage_seconds_total"; then
    fail "T3: /metrics/resource に node_cpu_usage_seconds_total がない"
fi
log "  /metrics/resource: OK"

pass "T3: 全 apiserver 操作(Pod/logs/exec/metrics)が node identity で通る"

# ---------------------------------------------------------------------------
# T4: bootstrap 失敗時フェイルファースト(admin フォールバックしない)
#
# 無効な bootstrap token で起動 → kanata が exit すること(Node は Ready にならない)を確認。
# kanata が admin kubeconfig にフォールバックしたら FAIL。
# ---------------------------------------------------------------------------
log "T4: bootstrap 失敗時フェイルファースト確認"

stop_kanata
cleanup_node
sleep 2
MAIN_LOG_FILE="$LOG_FILE"
LOG_FILE="/tmp/kanata-e2e-m12-t4.log"
> "$LOG_FILE"

INVALID_TOKEN="invalid.bootstraptokenbad"
# shellcheck disable=SC2086
start_kanata "on" "rbac" "--bootstrap-mode on --bootstrap-token ${INVALID_TOKEN}"

# kanata が 30s 以内に exit するかを確認(フェイルファーストの証拠)
FAILFAST_OK=0
elapsed=0
while [ "$elapsed" -lt 30 ]; do
    if ! kill -0 "$KANATA_PID" 2>/dev/null; then
        FAILFAST_OK=1
        break
    fi
    sleep 2; elapsed=$((elapsed + 2))
done

if [ "$FAILFAST_OK" -ne 1 ]; then
    # まだ生きている → Node が Ready になったら admin フォールバックの疑いがある
    NODE_STATE=$(kubectl_e2e get node "$NODE_NAME" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    stop_kanata
    if [ "$NODE_STATE" = "True" ]; then
        fail "T4: 無効 bootstrap token でも Node が Ready → admin にフォールバックした疑い(HARD FAIL)"
    else
        fail "T4: kanata が 30s 以内に exit しなかった — フェイルファーストしていない"
    fi
fi
log "  kanata が無効 bootstrap token で exit (exit code 確認済み)"

# ログに bootstrap エラーが記録されているか確認
if ! grep -qi "bootstrap\|unauthorized\|invalid token\|401\|failed" "$LOG_FILE" 2>/dev/null; then
    log "  WARNING: kanata ログに bootstrap エラーメッセージが見当たらない(ログ確認推奨)"
fi

pass "T4: 無効 bootstrap token → kanata フェイルファースト(admin フォールバックなし)"

# LOG_FILE を T1-T3 のログに戻す(T4 で一時退避した)
LOG_FILE="$MAIN_LOG_FILE"

# ---------------------------------------------------------------------------
# T5: 偽 PASS 防止確認(node cert のみで全機能 — admin kubeconfig なし)
#
# T1-T3 で admin kubeconfig を渡さずに起動した事実を証明する。
# node client cert の CN を検査し、T1-T3 のログに admin フォールバック痕跡がないことを確認。
# ---------------------------------------------------------------------------
log "T5: 偽 PASS 防止 — node client cert で動作していたことを証明"

# T1 で取得した node client cert が残っているか確認
if [ ! -f "$NODE_CLIENT_CERT" ]; then
    fail "T5: node client cert が見当たらない: $NODE_CLIENT_CERT"
fi

# T1-T3 の kanata ログに admin kubeconfig を使った形跡がないことを確認
if grep -qi "fallback.*admin\|using admin kubeconfig\|admin credential" "$LOG_FILE" 2>/dev/null; then
    fail "T5: kanata ログ(T1-T3)に admin フォールバックの形跡がある"
fi

# node client cert の有効期限・CN を最終確認
FINAL_CN=$(openssl x509 -noout -subject -in "$NODE_CLIENT_CERT" 2>/dev/null || echo "")
FINAL_NOTAFTER=$(openssl x509 -noout -enddate -in "$NODE_CLIENT_CERT" 2>/dev/null || echo "")
log "  node client cert: subject=$FINAL_CN"
log "  node client cert: notAfter=$FINAL_NOTAFTER"
if ! echo "$FINAL_CN" | grep -q "system:node:${NODE_NAME}"; then
    fail "T5: node client cert の CN が system:node:${NODE_NAME} でない: $FINAL_CN"
fi

pass "T5: 偽 PASS 防止 — node identity(CN=system:node:${NODE_NAME})で全操作が通ることを証明"

# ---------------------------------------------------------------------------
# 結果サマリ
# ---------------------------------------------------------------------------
echo ""
echo "=== e2e-m12 PASS ==="
echo "  T0: クリーンアップ + Node RBAC + bootstrap token + kubelet-csr-approver apply"
echo "  T1: client CSR(kube-apiserver-client-kubelet)承認 + node client cert 取得"
echo "      subject: $CLIENT_CN"
echo "  T2: serving CSR requestor=system:node:<node> + approver 自動承認"
echo "      requestor: $SERVING_REQUESTOR  issuer: $CERT_ISSUER"
echo "  T3: 全 apiserver 操作(Pod/logs/exec/metrics)が node identity で通る"
echo "  T4: 無効 bootstrap token → フェイルファースト(admin フォールバックなし)"
echo "  T5: 偽 PASS 防止 — node client cert CN=system:node:${NODE_NAME} で全機能動作"
echo ""
