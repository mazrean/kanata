#!/usr/bin/env bash
# e2e-m11.sh — M11 受け入れテスト: WebSocket exec/attach/portforward 認可(Part A)
#
# 検証シナリオ (Part A: WebSocket 401/403/101):
#   T0:  クリーンアップ + approve-csr.sh ループ開始
#   T1:  apiserver --kubelet-certificate-authority 有効確認
#   T2:  kanata --csr-mode on --auth-mode rbac 起動 → CSR 承認 → Node Ready
#   T3:  kubelet-serving.crt 保存確認(kind CA 署名)
#   T4:  allow SA / deny SA 作成
#   --- Part A 詳細(team-lead が A 実装を実機で見てから組む) ---
#   [T20: token なし exec WebSocket upgrade → 401]
#   [T21: deny SA token → 403]
#   [T22: allow SA token → 101 + echo 成功]
#   [T23: auth-mode none → token なし素通し(回帰)]
#   Tn:  クリーンアップ
#
# NOTE: Part D(kubelet-csr-approver 自動承認)は M12 繰延。
#   kanata が node identity(CN=system:node:<node>)で CSR を出すようになれば
#   e2e/manifests/kubelet-csr-approver.yaml を apply して approver に切り替える。
#   M11 では approve-csr.sh(手動ループ)で serving cert を取得する。
#
# 前提:
#   - make kind-up-m10 済み (kanata-m10 クラスタ、kubelet-certificate-authority 有効)
#   - make build 済み
#   - kanata-netd が起動中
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
LOG_FILE="/tmp/kanata-e2e-m11.log"
KANATA_PID=""
MAC_IP="${MAC_IP:-}"
CSR_LOOP_PID=""

# テスト用 SA 名(Part A)
SA_ALLOW="e2e-m11-ws-allow"
SA_DENY="e2e-m11-ws-deny"
CR_ALLOW="e2e-m11-ws-allow"

# approve-csr.sh をロード(手動 CSR 承認ループ)
# shellcheck source=approve-csr.sh
source "$SCRIPT_DIR/approve-csr.sh"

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

cleanup_resources() {
    kubectl_e2e delete sa "$SA_ALLOW" "$SA_DENY" \
        -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrole "$CR_ALLOW" \
        --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrolebinding "${CR_ALLOW}-binding" \
        --ignore-not-found 2>/dev/null || true
}

start_kanata() {
    local csr_mode="${1:-off}"
    local auth_mode="${2:-none}"
    log "kanata 起動 (--csr-mode $csr_mode --auth-mode $auth_mode): $KANATA_BIN"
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

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_orphan_shims; cleanup_resources; cleanup_node; [ -n "$CSR_LOOP_PID" ] && kill "$CSR_LOOP_PID" 2>/dev/null || true' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m11 開始 ==="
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
# T0: クリーンアップ + approve-csr.sh ループをバックグラウンドで開始
#
# e2e-m10 と同じ手動 CSR 承認ループを使う(M12 で node identity 化が済んだら
# kubelet-csr-approver に切り替える)。
# control-plane の kubelet も kubelet-serving CSR を発行するため、
# kanata 起動前からループを走らせる。
# ---------------------------------------------------------------------------
log "T0: クリーンアップ + CSR approve ループ開始"
stop_kanata
cleanup_orphan_shims
cleanup_resources
cleanup_node

if [ -d "$RUN_DIR" ]; then
    rm -f "$RUN_DIR"/*.meta "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock \
           "$RUN_DIR"/*.ready "$RUN_DIR"/*.exit \
           "$RUN_DIR"/kubelet-serving.crt "$RUN_DIR"/kubelet-serving.key 2>/dev/null || true
    log "  run-dir stale files cleared: $RUN_DIR"
fi

(
    while true; do
        PENDING=$(kubectl --context "$KUBE_CONTEXT" get csr -o json 2>/dev/null \
            | python3 -c "
import sys, json
data = json.load(sys.stdin)
for item in data.get('items', []):
    signer = item.get('spec', {}).get('signerName', '')
    conditions = item.get('status', {}).get('conditions', [])
    types = [c.get('type','') for c in conditions]
    if signer == 'kubernetes.io/kubelet-serving' and 'Approved' not in types:
        print(item['metadata']['name'])
" 2>/dev/null || true)
        if [ -n "$PENDING" ]; then
            echo "[csr-loop] $(date '+%H:%M:%S') Pending CSR を approve:"
            echo "$PENDING" | while read -r name; do
                echo "  kubectl certificate approve $name"
                kubectl --context "$KUBE_CONTEXT" certificate approve "$name" 2>/dev/null || true
            done
        fi
        sleep 3
    done
) &
CSR_LOOP_PID=$!
log "  CSR approve ループ起動 (PID=$CSR_LOOP_PID)"

pass "T0: クリーンアップ + CSR approve ループ開始"

# ---------------------------------------------------------------------------
# T1: apiserver --kubelet-certificate-authority 有効確認
# ---------------------------------------------------------------------------
log "T1: apiserver --kubelet-certificate-authority 確認"

APISERVER_ARGS=$(kubectl_e2e get pod -n kube-system -l component=kube-apiserver \
    -o jsonpath='{.items[0].spec.containers[0].command}' 2>/dev/null || echo "")

if ! echo "$APISERVER_ARGS" | grep -q "kubelet-certificate-authority"; then
    log "  apiserver args: $APISERVER_ARGS"
    fail "T1: apiserver に --kubelet-certificate-authority が設定されていない (cluster-m10.yaml を確認)"
fi
log "  apiserver: --kubelet-certificate-authority 確認"

pass "T1: apiserver kubelet-certificate-authority 有効確認"

# ---------------------------------------------------------------------------
# T2: kanata --csr-mode on --auth-mode rbac 起動 → CSR 承認 → Node Ready
# ---------------------------------------------------------------------------
log "T2: kanata --csr-mode on --auth-mode rbac 起動 → Node Ready"

> "$LOG_FILE"
start_kanata "on" "rbac"

log "  CSR bootstrap + Node Ready 待機 (最大 ${READY_TIMEOUT}s)"
if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T2: Node Ready タイムアウト (${READY_TIMEOUT}s)"
fi
log "  Node Ready (--csr-mode on --auth-mode rbac)"

ISSUED=$(kubectl_e2e get csr -o json 2>/dev/null \
    | python3 -c "
import sys, json
data = json.load(sys.stdin)
count = 0
for item in data.get('items', []):
    signer = item.get('spec', {}).get('signerName', '')
    conditions = item.get('status', {}).get('conditions', [])
    types = [c.get('type','') for c in conditions]
    cert = item.get('status', {}).get('certificate', '')
    if signer == 'kubernetes.io/kubelet-serving' and 'Approved' in types and cert:
        count += 1
print(count)
" 2>/dev/null || echo "0")

if [ "${ISSUED:-0}" -lt 1 ]; then
    fail "T2: kubelet-serving CSR が Approved,Issued にならなかった"
fi
log "  kubelet-serving CSR Approved,Issued: ${ISSUED} 件"

pass "T2: CSR 承認 + Node Ready (--csr-mode on --auth-mode rbac)"

# ---------------------------------------------------------------------------
# T3: kubelet-serving.crt 保存確認(kind CA 署名)
# ---------------------------------------------------------------------------
log "T3: kubelet-serving.crt 保存確認"

CERT_PATH="$RUN_DIR/kubelet-serving.crt"
if [ ! -f "$CERT_PATH" ]; then
    fail "T3: kubelet-serving.crt が保存されていない: $CERT_PATH"
fi

CERT_ISSUER=$(openssl x509 -noout -issuer -in "$CERT_PATH" 2>/dev/null || echo "")
log "  issuer: $CERT_ISSUER"

if echo "$CERT_ISSUER" | grep -q "kanata-kubelet"; then
    fail "T3: issuer が自己署名(kanata-kubelet) — CSR cert が使われていない"
fi

pass "T3: kubelet-serving.crt 保存確認 (issuer: $CERT_ISSUER)"

# ---------------------------------------------------------------------------
# T4: Part A 用 SA 作成 (exec/attach/portforward create 権限あり/なし)
#
# Part A 詳細(T20-T23)は team-lead が A 実装を実機で確認してから追加する。
# ---------------------------------------------------------------------------
log "T4: Part A 用 SA 作成"

kubectl_e2e apply -f - <<YAML
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SA_ALLOW}
  namespace: ${TEST_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${CR_ALLOW}
rules:
  - apiGroups: [""]
    resources: ["pods/exec", "pods/attach", "pods/portforward"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${CR_ALLOW}-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${CR_ALLOW}
subjects:
  - kind: ServiceAccount
    name: ${SA_ALLOW}
    namespace: ${TEST_NS}
YAML

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SA_DENY}
  namespace: ${TEST_NS}
YAML

log "  allow SA: $SA_ALLOW (pods/exec, pods/attach, pods/portforward create)"
log "  deny SA:  $SA_DENY (権限なし)"

pass "T4: Part A 用 SA 作成完了 (allow=$SA_ALLOW, deny=$SA_DENY)"

# ---------------------------------------------------------------------------
# Part A 詳細(T20-T23)はここに追加予定
# team-lead が A 実装(KubeletServer.swift shouldUpgrade 認可)を
# 実機で確認してから組み込む。
# ---------------------------------------------------------------------------
log ""
log "--- Part A 詳細(T20-T23)は team-lead が A 実装後に追加 ---"
log "  環境: MAC_IP=$MAC_IP KUBELET_PORT=$KUBELET_PORT"
log "  allow SA token: kubectl --context $KUBE_CONTEXT create token $SA_ALLOW -n $TEST_NS"
log "  deny SA token:  kubectl --context $KUBE_CONTEXT create token $SA_DENY -n $TEST_NS"
log ""

# ---------------------------------------------------------------------------
# 結果サマリ(骨格部分)
# ---------------------------------------------------------------------------
echo ""
echo "=== e2e-m11 骨格 PASS ==="
echo "  T0: クリーンアップ + CSR approve ループ開始"
echo "  T1: apiserver kubelet-certificate-authority 有効確認"
echo "  T2: CSR 承認 + Node Ready (--csr-mode on --auth-mode rbac)"
echo "  T3: kubelet-serving.crt 保存確認 (kind CA 署名)"
echo "  T4: Part A 用 SA 作成 (allow=$SA_ALLOW / deny=$SA_DENY)"
echo "  [T20-T23: Part A 詳細は team-lead が A 実装後に追加]"
echo ""
echo "  [issuer: $CERT_ISSUER]"
echo "  [Approved,Issued CSR 件数: $ISSUED]"
echo ""
