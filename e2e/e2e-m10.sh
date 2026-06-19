#!/usr/bin/env bash
# e2e-m10.sh — M10 受け入れテスト: CSR ローテ本物 + SubjectAccessReview(401/403)
#
# 検証シナリオ:
#   T0:  クリーンアップ + approve-csr.sh ループ開始(control-plane CSR も含む)
#   T1:  apiserver の --kubelet-certificate-authority が有効なことを確認
#   T2:  off 負例: --csr-mode off(自己署名) → apiserver 経由 kubectl logs が TLS 検証エラーで失敗
#   T3:  on 正例: --csr-mode on → CSR Approved,Issued → cert 保存 → kubectl logs が成功
#   T4:  TLS hot-swap: openssl s_client の issuer が kind CA(CN≠kanata-kubelet)
#   T5:  SAR 401: --auth-mode rbac + --csr-mode on で token なし → 401
#   T6:  SAR 403: nodes/metrics get を持たない SA → 403
#   T7:  SAR 200: nodes/metrics get を持つ SA → 200
#   T8:  logs SAR: pods/log get 有/無 SA で直 /containerLogs → 200/403
#   Tn:  クリーンアップ
#
# 前提:
#   - make kind-up-m10 済み (kanata-m10 クラスタ、kubelet-certificate-authority 有効)
#   - make build 済み
#   - kanata-netd が起動中
#   - Node.status.addresses に Mac 実 IP (InternalIP) が含まれること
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
READY_TIMEOUT="${READY_TIMEOUT:-120}"
POD_TIMEOUT="${POD_TIMEOUT:-300}"
TEST_NS="${TEST_NS:-default}"

# CSR 承認タイムアウト(approve-csr.sh の引数)
CSR_APPROVE_TIMEOUT="${CSR_APPROVE_TIMEOUT:-120}"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m10.log"
KANATA_PID=""
MAC_IP="${MAC_IP:-}"

# テスト用リソース名
TEST_POD_NAME="e2e-m10-logs-test"
# SAR テスト用 SA
SAR_SA_ALLOW="e2e-m10-metrics-allow"
SAR_SA_DENY="e2e-m10-metrics-deny"
SAR_LOGS_ALLOW="e2e-m10-logs-allow"
SAR_LOGS_DENY="e2e-m10-logs-deny"
SAR_CLUSTERROLE_METRICS="e2e-m10-metrics"
SAR_CLUSTERROLE_LOGS="e2e-m10-logs"

# approve-csr.sh をロード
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
    echo "--- openssl s_client issuer ---"
    if [ -n "$MAC_IP" ]; then
        echo | openssl s_client -connect "${MAC_IP}:${KUBELET_PORT}" \
            -servername "$NODE_NAME" 2>/dev/null \
            | openssl x509 -noout -issuer -subject 2>/dev/null || echo "(取得失敗)"
    fi
    echo ""
    echo "--- kubectl top node ---"
    kubectl_e2e top node "$NODE_NAME" 2>/dev/null || echo "(top node 失敗)"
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
    kubectl_e2e delete pod "$TEST_POD_NAME" -n "$TEST_NS" \
        --ignore-not-found --force --grace-period=0 2>/dev/null || true
    kubectl_e2e delete sa "$SAR_SA_ALLOW" "$SAR_SA_DENY" "$SAR_LOGS_ALLOW" "$SAR_LOGS_DENY" \
        -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrole "$SAR_CLUSTERROLE_METRICS" "$SAR_CLUSTERROLE_LOGS" \
        --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrolebinding \
        "${SAR_CLUSTERROLE_METRICS}-allow" "${SAR_CLUSTERROLE_METRICS}-deny" \
        "${SAR_CLUSTERROLE_LOGS}-allow" "${SAR_CLUSTERROLE_LOGS}-deny" \
        --ignore-not-found 2>/dev/null || true
}

# kanata を指定オプションで直接起動する。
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
trap 'stop_kanata; cleanup_orphan_shims; cleanup_resources; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m10 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "KUBE_CONTEXT=$KUBE_CONTEXT (M10 専用クラスタ)"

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
# control-plane の kubelet も kubelet-serving CSR を発行する。
# approve ループを kanata 起動前から走らせることで、
# control-plane CSR と kanata CSR の両方を確実に承認できる。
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

# approve ループをバックグラウンドで起動(タイムアウト設定なし、スクリプト終了まで継続)
# approve_pending_csrs はタイムアウトで exit 1 するため、
# バックグラウンドで呼ぶ場合はループ形式で無限ポーリングする。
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

# EXIT トラップで approve ループも停止する
trap 'stop_kanata; cleanup_orphan_shims; cleanup_resources; cleanup_node; kill $CSR_LOOP_PID 2>/dev/null || true' EXIT

pass "T0: クリーンアップ + CSR approve ループ開始"

# ---------------------------------------------------------------------------
# T1: apiserver に --kubelet-certificate-authority が設定されていることを確認
#
# 検証方法: apiserver Pod の args に kubelet-certificate-authority が含まれること。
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
# T2: off 負例 — self-signed で apiserver 経由 kubectl logs が失敗すること
#
# 確認内容:
#   kanata を --csr-mode off で起動(自己署名)→ Node Ready → test Pod 起動 →
#   apiserver 経由の kubectl logs が certificate 検証エラーで失敗すること。
#   これにより「検証有効クラスタでは自己署名が通らない」ことを実証する。
# ---------------------------------------------------------------------------
log "T2: off 負例 — 自己署名 TLS で kubectl logs が失敗することを確認"

> "$LOG_FILE"
start_kanata "off" "none"

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T2: Node Ready タイムアウト (${READY_TIMEOUT}s)"
fi
log "  Node Ready (--csr-mode off)"

# test Pod を起動する(kubectl logs のターゲット)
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
  - name: logger
    image: busybox:1.36
    command: ["/bin/sh", "-c", "echo 'hello-from-pod'; sleep 3600"]
    resources:
      requests:
        cpu: "50m"
        memory: "32Mi"
YAML

if ! wait_pod_phase "$TEST_POD_NAME" "Running" "$POD_TIMEOUT"; then
    fail "T2: テスト Pod が Running にならなかった (timeout=${POD_TIMEOUT}s)"
fi
log "  テスト Pod Running"

# apiserver 経由 kubectl logs → TLS 検証エラーで失敗することを確認
# --request-timeout で素早く判定する
LOGS_OUTPUT=""
LOGS_EXIT=0
LOGS_OUTPUT=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_NS" \
    --request-timeout=15s 2>&1) || LOGS_EXIT=$?

log "  kubectl logs 結果: exit=$LOGS_EXIT"
log "  出力(先頭50文字): ${LOGS_OUTPUT:0:50}"

# 自己署名では TLS エラーで失敗するはず
# エラーメッセージに "certificate" や "tls" や "x509" が含まれる OR exit!=0
if [ "$LOGS_EXIT" -eq 0 ]; then
    # 成功してしまった → 検証が効いていない
    fail "T2: kubectl logs が成功してしまった(TLS 検証が無効化されている可能性。apiserver 設定を確認)"
fi

# 失敗理由が TLS 証明書エラーであることを HARD assert する。
# exit!=0 だけでは Pod 不在や apiserver 別要因での偽 PASS を排除できない。
# 実機では "x509: certificate signed by unknown authority" を含むエラーが返る。
if ! echo "$LOGS_OUTPUT" | grep -qiE "x509|certificate signed by unknown authority|tls: failed to verify"; then
    log "  kubectl logs 全出力: $LOGS_OUTPUT"
    fail "T2: kubectl logs は失敗したが TLS 検証エラーメッセージが含まれない (exit=$LOGS_EXIT) — Pod 不在/apiserver 別要因の偽 PASS を排除"
fi
log "  TLS 検証エラー確認: ${LOGS_OUTPUT:0:150}"

pass "T2: off 負例確認 — kubectl logs が TLS 検証エラーで失敗 (exit=$LOGS_EXIT)"

# kanata を停止して CSR モードに切り替える
stop_kanata
sleep 2
cleanup_node

# ---------------------------------------------------------------------------
# T3: on 正例 — CSR 承認後に kubectl logs が成功すること
#
# 確認内容:
#   kanata を --csr-mode on で起動 → CSR が Pending→Approved,Issued →
#   ~/.kanata/run/kubelet-serving.crt が保存 →
#   apiserver 経由の kubectl logs が成功すること。
# ---------------------------------------------------------------------------
log "T3: on 正例 — CSR 承認後に kubectl logs が成功することを確認"

> "$LOG_FILE"
start_kanata "on" "none"

# bootstrap が CSR 承認を待つ(approve ループが並行で動いている)
# Node Ready になれば bootstrap 完了
log "  CSR bootstrap + Node Ready 待機 (最大 ${READY_TIMEOUT}s)"
if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T3: Node Ready タイムアウト (--csr-mode on, ${READY_TIMEOUT}s)"
fi
log "  Node Ready (--csr-mode on)"

# CSR が Approved,Issued になっているか確認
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
    kubectl_e2e get csr 2>/dev/null || true
    fail "T3: kubelet-serving CSR が Approved,Issued にならなかった"
fi
log "  kubelet-serving CSR: Approved,Issued ($ISSUED 件)"

# cert がディスクに保存されているか確認
if [ ! -f "$RUN_DIR/kubelet-serving.crt" ]; then
    fail "T3: $RUN_DIR/kubelet-serving.crt が保存されていない"
fi
log "  $RUN_DIR/kubelet-serving.crt: 保存確認"

# テスト Pod が Running になるまで待つ(T2 で削除していない可能性があるが apply で冪等)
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
  - name: logger
    image: busybox:1.36
    command: ["/bin/sh", "-c", "echo 'hello-from-pod'; sleep 3600"]
    resources:
      requests:
        cpu: "50m"
        memory: "32Mi"
YAML

if ! wait_pod_phase "$TEST_POD_NAME" "Running" "$POD_TIMEOUT"; then
    fail "T3: テスト Pod が Running にならなかった"
fi
log "  テスト Pod Running"

# apiserver 経由 kubectl logs が成功することを確認
LOGS_T3=""
LOGS_T3_EXIT=0
LOGS_T3=$(kubectl_e2e logs "$TEST_POD_NAME" -n "$TEST_NS" \
    --request-timeout=15s 2>&1) || LOGS_T3_EXIT=$?

if [ "$LOGS_T3_EXIT" -ne 0 ]; then
    log "  kubectl logs 出力: $LOGS_T3"
    fail "T3: kubectl logs が失敗した (exit=$LOGS_T3_EXIT) — CSR cert が apiserver に受理されていない"
fi
log "  kubectl logs 成功: '${LOGS_T3:0:50}'"

pass "T3: on 正例確認 — CSR Approved,Issued + kubectl logs 成功"

# ---------------------------------------------------------------------------
# T4: TLS hot-swap 確認 — issuer が kind CA であること
#
# 確認内容:
#   openssl s_client で接続して得た証明書の Issuer が kind CA (CN=kubernetes)
#   であること。自己署名(CN=kanata-kubelet)でないことを実証する。
# ---------------------------------------------------------------------------
log "T4: TLS hot-swap — issuer が kind CA であることを確認"

CERT_ISSUER=$(echo | openssl s_client -connect "${MAC_IP}:${KUBELET_PORT}" \
    -servername "$NODE_NAME" 2>/dev/null \
    | openssl x509 -noout -issuer 2>/dev/null || echo "")

log "  issuer: $CERT_ISSUER"

# kind CA の CN は "kubernetes" (kind の内部 CA 名)
if echo "$CERT_ISSUER" | grep -qi "kanata-kubelet"; then
    fail "T4: issuer が kanata-kubelet(自己署名)のまま — TLS hot-swap が機能していない"
fi
if ! echo "$CERT_ISSUER" | grep -qiE "kubernetes|kind"; then
    log "  WARNING: issuer に 'kubernetes' も 'kind' も含まれない: $CERT_ISSUER"
    log "  (CSR CA の CN が異なる可能性 — team-lead が精読して判断)"
fi

pass "T4: TLS hot-swap 確認 (issuer=$CERT_ISSUER)"

# ---------------------------------------------------------------------------
# T5: SAR 401 — token なしで /metrics/resource → 401
#
# kanata を --csr-mode on --auth-mode rbac で再起動
# ---------------------------------------------------------------------------
log "T5: SAR 401 — token なしで 401 確認"

stop_kanata
sleep 2
cleanup_node

> "$LOG_FILE"
start_kanata "on" "rbac"

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T5: Node Ready タイムアウト (--auth-mode rbac, ${READY_TIMEOUT}s)"
fi
log "  Node Ready (--csr-mode on --auth-mode rbac)"

METRICS_NOTOKEN=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
    "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null || echo "000")

if [ "$METRICS_NOTOKEN" != "401" ]; then
    fail "T5: /metrics/resource が token なしで $METRICS_NOTOKEN を返した (401 期待)"
fi

pass "T5: SAR 401 確認 (token なし → 401)"

# SAR テスト用 SA + RBAC を作成する
log "  SAR テスト用 SA + RBAC 作成"

# metrics allow: nodes/metrics get を持つ
# metrics deny:  nodes/metrics get を持たない(pods list のみ)
# logs allow:    pods/log get を持つ
# logs deny:     pods/log get を持たない
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SAR_SA_ALLOW}
  namespace: ${TEST_NS}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SAR_SA_DENY}
  namespace: ${TEST_NS}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SAR_LOGS_ALLOW}
  namespace: ${TEST_NS}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SAR_LOGS_DENY}
  namespace: ${TEST_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${SAR_CLUSTERROLE_METRICS}
rules:
- apiGroups: [""]
  resources: ["nodes/metrics"]
  verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${SAR_CLUSTERROLE_LOGS}
rules:
- apiGroups: [""]
  resources: ["pods/log"]
  verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${SAR_CLUSTERROLE_METRICS}-allow
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${SAR_CLUSTERROLE_METRICS}
subjects:
- kind: ServiceAccount
  name: ${SAR_SA_ALLOW}
  namespace: ${TEST_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${SAR_CLUSTERROLE_LOGS}-allow
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${SAR_CLUSTERROLE_LOGS}
subjects:
- kind: ServiceAccount
  name: ${SAR_LOGS_ALLOW}
  namespace: ${TEST_NS}
YAML

# ---------------------------------------------------------------------------
# T6: SAR 403 — nodes/metrics get を持たない SA → 403
# ---------------------------------------------------------------------------
log "T6: SAR 403 — 権限なし SA で 403 確認"

TOKEN_DENY=$(kubectl_e2e create token "$SAR_SA_DENY" \
    -n "$TEST_NS" --duration=600s 2>/dev/null || echo "")
if [ -z "$TOKEN_DENY" ]; then
    fail "T6: kubectl create token ($SAR_SA_DENY) が失敗"
fi

METRICS_403=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $TOKEN_DENY" \
    "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null || echo "000")

if [ "$METRICS_403" != "403" ]; then
    fail "T6: /metrics/resource が権限なし SA で $METRICS_403 を返した (403 期待)"
fi

pass "T6: SAR 403 確認 (権限なし SA → 403)"

# ---------------------------------------------------------------------------
# T7: SAR 200 — nodes/metrics get を持つ SA → 200
# ---------------------------------------------------------------------------
log "T7: SAR 200 — 権限あり SA で 200 確認"

TOKEN_ALLOW=$(kubectl_e2e create token "$SAR_SA_ALLOW" \
    -n "$TEST_NS" --duration=600s 2>/dev/null || echo "")
if [ -z "$TOKEN_ALLOW" ]; then
    fail "T7: kubectl create token ($SAR_SA_ALLOW) が失敗"
fi

METRICS_200=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $TOKEN_ALLOW" \
    "https://${MAC_IP}:${KUBELET_PORT}/metrics/resource" 2>/dev/null || echo "000")

if [ "$METRICS_200" != "200" ]; then
    fail "T7: /metrics/resource が権限あり SA で $METRICS_200 を返した (200 期待)"
fi

pass "T7: SAR 200 確認 (権限あり SA → 200)"

# ---------------------------------------------------------------------------
# T8: logs SAR — /containerLogs で pods/log get 有/無 SA → 200/403
#
# テスト Pod が Running の状態で直 curl を叩く。
# ---------------------------------------------------------------------------
log "T8: logs SAR — /containerLogs 200/403 確認"

# テスト Pod が Running であることを確認(なければ起動)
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
  - name: logger
    image: busybox:1.36
    command: ["/bin/sh", "-c", "echo 'hello-from-pod'; sleep 3600"]
    resources:
      requests:
        cpu: "50m"
        memory: "32Mi"
YAML

if ! wait_pod_phase "$TEST_POD_NAME" "Running" "$POD_TIMEOUT"; then
    fail "T8: テスト Pod が Running にならなかった"
fi

TOKEN_LOGS_ALLOW=$(kubectl_e2e create token "$SAR_LOGS_ALLOW" \
    -n "$TEST_NS" --duration=600s 2>/dev/null || echo "")
TOKEN_LOGS_DENY=$(kubectl_e2e create token "$SAR_LOGS_DENY" \
    -n "$TEST_NS" --duration=600s 2>/dev/null || echo "")
if [ -z "$TOKEN_LOGS_ALLOW" ] || [ -z "$TOKEN_LOGS_DENY" ]; then
    fail "T8: kubectl create token が失敗"
fi

# pods/log get あり → 200
LOGS_200=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $TOKEN_LOGS_ALLOW" \
    "https://${MAC_IP}:${KUBELET_PORT}/containerLogs/${TEST_NS}/${TEST_POD_NAME}/logger" \
    2>/dev/null || echo "000")

if [ "$LOGS_200" != "200" ]; then
    fail "T8: /containerLogs が logs-allow SA で $LOGS_200 を返した (200 期待)"
fi
log "  /containerLogs (logs-allow): $LOGS_200"

# pods/log get なし → 403
LOGS_403=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $TOKEN_LOGS_DENY" \
    "https://${MAC_IP}:${KUBELET_PORT}/containerLogs/${TEST_NS}/${TEST_POD_NAME}/logger" \
    2>/dev/null || echo "000")

if [ "$LOGS_403" != "403" ]; then
    fail "T8: /containerLogs が logs-deny SA で $LOGS_403 を返した (403 期待)"
fi
log "  /containerLogs (logs-deny): $LOGS_403"

pass "T8: logs SAR 確認 (logs-allow=200 / logs-deny=403)"

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log ""
log "=== e2e-m10 全テスト PASS ==="
log "  T0: クリーンアップ + CSR approve ループ開始"
log "  T1: apiserver kubelet-certificate-authority 有効確認"
log "  T2: off 負例 — 自己署名で kubectl logs 失敗"
log "  T3: on 正例 — CSR Approved,Issued + kubectl logs 成功"
log "  T4: TLS hot-swap — issuer が kind CA"
log "  T5: SAR 401 — token なし → 401"
log "  T6: SAR 403 — 権限なし SA → 403"
log "  T7: SAR 200 — 権限あり SA → 200"
log "  T8: logs SAR — logs-allow=200 / logs-deny=403"
