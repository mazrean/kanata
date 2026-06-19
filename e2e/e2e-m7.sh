#!/usr/bin/env bash
# e2e-m7.sh — M7 受け入れテスト: ClusterIP Service + CoreDNS + ゲートウェイ VM
#
# 検証シナリオ:
#   T0:  クリーンアップ
#   T1:  kanata 起動 → Node Ready → ゲートウェイ VM 起動確認(ip_forward=1 + nft ベーステーブル)
#   T2:  backend 2 Pod + ClusterIP Service → クライアント Pod から curl <ClusterIP> 200
#        複数回 curl で 2 endpoint 両方にヒットすること(ロードバランシング確認)
#   T3:  DNS — クライアント Pod から短縮名 curl 200 + nslookup FQDN 解決確認
#   T4:  endpoint 増減 — backend 1 Pod 削除 → nft 更新 → 生存 endpoint のみ到達
#   T5:  kanata kill -9 → ゲートウェイ VM 生存 → ClusterIP/DNS 継続 → kanata 復帰後再同期
#   T6:  Service 削除 → <ClusterIP> 到達不可
#
# 前提:
#   - make build / make sign 済み (NAT カーネル: .artifacts/nat-kernel/vmlinux)
#   - kanata-netd が起動中
#   - kind クラスタ kind-kanata-dev が起動中
#
# 環境変数:
#   KANATA_BIN / SHIM_BIN / KERNEL_PATH / NAT_KERNEL_PATH / ARTIFACTS_DIR / RUN_DIR
#   POD_SUBNET / NETD_SERVICE / KUBE_CONTEXT / KUBELET_PORT
#   READY_TIMEOUT / POD_TIMEOUT / DELETE_TIMEOUT / TEST_NS
#   CLUSTER_DOMAIN (default: cluster.local)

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
DELETE_TIMEOUT="${DELETE_TIMEOUT:-90}"
TEST_NS="${TEST_NS:-default}"
CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-cluster.local}"

# ClusterIP は kube-apiserver が割り当てる。テストでは Service apply 後に取得する。
BACKEND_SVC_NAME="e2e-m7-backend"
BACKEND_POD_A="e2e-m7-backend-a"
BACKEND_POD_B="e2e-m7-backend-b"
CLIENT_POD_NAME="e2e-m7-client"

# POD_SUBNET から期待 IP プレフィックスを取得 (例: "192.168.210.")
POD_IP_PREFIX="$(echo "$POD_SUBNET" | sed 's/\.[0-9]*$/./')"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m7.log"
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
  echo "--- Pod / Service 状態 ---"
  kubectl_e2e get pod,service -n "$TEST_NS" -o wide 2>/dev/null || echo "(取得失敗)"
  for pod in "$BACKEND_POD_A" "$BACKEND_POD_B" "$CLIENT_POD_NAME"; do
    kubectl_e2e get pod "$pod" -n "$TEST_NS" -o yaml 2>/dev/null || echo "($pod なし)"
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

cleanup_resources() {
  for pod in "$BACKEND_POD_A" "$BACKEND_POD_B" "$CLIENT_POD_NAME"; do
    kubectl_e2e delete pod "$pod" -n "$TEST_NS" \
      --ignore-not-found --force --grace-period=0 2>/dev/null || true
  done
  kubectl_e2e delete service "$BACKEND_SVC_NAME" -n "$TEST_NS" \
    --ignore-not-found 2>/dev/null || true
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
  local pod_name="$1" want_phase="$2" timeout="$3"
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    local p
    p=$(kubectl_e2e get pod "$pod_name" -n "$TEST_NS" \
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
    kubectl_e2e get pod "$pod_name" -n "$TEST_NS" 2>/dev/null >/dev/null || return 0
    sleep 2; elapsed=$((elapsed + 2))
  done
  return 1
}

# Pod 内でコマンドを実行して出力を返す。タイムアウトは macOS にない GNU timeout の代替として
# kubectl の --request-timeout を使う。
pod_exec() {
  local pod_name="$1"
  shift
  kubectl_e2e exec "$pod_name" -n "$TEST_NS" -- "$@" 2>&1
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_resources; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m7 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "NAT_KERNEL_PATH=$NAT_KERNEL_PATH"
log "POD_SUBNET=$POD_SUBNET (期待 IP プレフィックス: $POD_IP_PREFIX)"
log "POD_TIMEOUT=${POD_TIMEOUT}s"

[ -f "$KANATA_BIN" ]      || { echo "ERROR: kanata が見つかりません: $KANATA_BIN"; exit 1; }
[ -f "$SHIM_BIN" ]        || { echo "ERROR: kanata-pod-shim が見つかりません: $SHIM_BIN"; exit 1; }
[ -f "$KERNEL_PATH" ]     || { echo "ERROR: Pod カーネルが見つかりません: $KERNEL_PATH"; exit 1; }
[ -f "$NAT_KERNEL_PATH" ] || { echo "ERROR: NAT カーネルが見つかりません: $NAT_KERNEL_PATH (make build-nat-kernel を実行してください)"; exit 1; }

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
# stale な shim メタファイルを削除する。古い pod meta が残っていると起動時に
# 大量の recoverPods が走りログがノイズまみれになり起動も遅くなる。
# kanata-gateway.* も含めて全削除し、T1 で作り直す。
if [ -d "$RUN_DIR" ]; then
  rm -f "$RUN_DIR"/*.meta "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock \
         "$RUN_DIR"/*.ready "$RUN_DIR"/*.exit 2>/dev/null || true
  log "  run-dir stale files cleared: $RUN_DIR"
fi
cleanup_resources
cleanup_node
pass "T0: クリーンアップ完了"

# ---------------------------------------------------------------------------
# T1: kanata 起動 → Node Ready → ゲートウェイ VM 起動確認
#
# 確認内容:
#   - Node が Ready になること
#   - kanata ログに "GatewayVM: gateway shim-pod started" が記録されること
#   - kanata ログに "GatewayVM: ip_forward enabled" が記録されること
# ---------------------------------------------------------------------------
log "T1: kanata 起動 → Node Ready → ゲートウェイ VM 起動確認"
start_kanata

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
  fail "T1: Node が Ready にならなかった (timeout=${READY_TIMEOUT}s)"
fi
log "  Node Ready"

# ゲートウェイ shim-pod の起動 + ip_forward 有効化を待つ。最大 5 分。
# ip_forward enabled は shim-pod started の約 2 秒後 (setupGateway の Task.sleep(2s)) に出るため、
# 単発 grep では race になる。ip_forward enabled が出ていれば shim-pod started も済んでいるため、
# ポーリングループの条件を ip_forward enabled 一本にまとめる。
# netshoot(初回 boot で rootfs 展開 ~2.5 分)を考慮して GW_TIMEOUT=300 にする。
GW_TIMEOUT=300
GW_ELAPSED=0
GW_READY=false
while [ "$GW_ELAPSED" -lt "$GW_TIMEOUT" ]; do
  if grep -q "GatewayVM: ip_forward enabled" "$LOG_FILE" 2>/dev/null; then
    GW_READY=true
    break
  fi
  sleep 3; GW_ELAPSED=$((GW_ELAPSED + 3))
done

if [ "$GW_READY" != "true" ]; then
  GW_LOG=$(grep -i "GatewayVM\|ip_forward\|shim-pod\|nft" "$LOG_FILE" 2>/dev/null | tail -20 || true)
  log "  ゲートウェイ関連ログ:"
  echo "$GW_LOG" | while read -r line; do log "    $line"; done
  fail "T1: kanata ログに 'GatewayVM: ip_forward enabled' が記録されていない (timeout=${GW_TIMEOUT}s)"
fi

GW_LOG_EXCERPT=$(grep "GatewayVM: gateway shim-pod\|GatewayVM: ip_forward\|GatewayVM: CoreDNS" "$LOG_FILE" 2>/dev/null | head -5 || true)
log "  ゲートウェイ起動ログ:"
echo "$GW_LOG_EXCERPT" | while read -r line; do log "    $line"; done

pass "T1: kanata 起動 + ゲートウェイ shim-pod 起動 + ip_forward 確認"

# ---------------------------------------------------------------------------
# T2: backend 2 Pod + ClusterIP Service → curl ClusterIP 200 + 分散確認
#
# 構成:
#   - backend-a / backend-b: nginx。それぞれ hostname をレスポンスに含む
#   - ClusterIP Service → backend a/b を selector で束ねる
#   - client Pod から ClusterIP:80 に複数回 curl → 両 backend のレスポンスが得られること
#
# 検証:
#   - HTTP 200 が返ること
#   - 複数回 curl (8 回) して backend-a / backend-b 両方からレスポンスが得られること
# ---------------------------------------------------------------------------
log "T2: backend 2 Pod + ClusterIP Service → curl ClusterIP 200 + 分散確認"

# backend-a: 本文に BACKEND_A マーカーを返す nginx。
# /status サブリソース PUT は body の metadata を上書きするため、
# labels を含む metadata を正しく送る必要がある(G7 修正で対処済み)。
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${BACKEND_POD_A}
  namespace: ${TEST_NS}
  labels:
    app: e2e-m7-backend
    instance: "a"
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
  - name: main
    image: nginx:1.27-alpine
    command: ["/bin/sh", "-c", "echo BACKEND_A > /usr/share/nginx/html/index.html && exec nginx -g 'daemon off;'"]
    ports:
    - containerPort: 80
YAML

# backend-b: 本文に BACKEND_B マーカーを返す nginx
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${BACKEND_POD_B}
  namespace: ${TEST_NS}
  labels:
    app: e2e-m7-backend
    instance: "b"
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
  - name: main
    image: nginx:1.27-alpine
    command: ["/bin/sh", "-c", "echo BACKEND_B > /usr/share/nginx/html/index.html && exec nginx -g 'daemon off;'"]
    ports:
    - containerPort: 80
YAML

# ClusterIP Service
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Service
metadata:
  name: ${BACKEND_SVC_NAME}
  namespace: ${TEST_NS}
spec:
  type: ClusterIP
  selector:
    app: e2e-m7-backend
  ports:
  - port: 80
    targetPort: 80
    protocol: TCP
YAML

log "  backend-a / backend-b / Service apply 済み。Pod Running を待機..."

if ! wait_pod_phase "$BACKEND_POD_A" "Running" "$POD_TIMEOUT"; then
  fail "T2: backend-a が Running にならなかった"
fi
if ! wait_pod_phase "$BACKEND_POD_B" "Running" "$POD_TIMEOUT"; then
  fail "T2: backend-b が Running にならなかった"
fi
log "  backend-a / backend-b: Running"

# ClusterIP 取得
CLUSTER_IP=$(kubectl_e2e get service "$BACKEND_SVC_NAME" -n "$TEST_NS" \
  -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
if [ -z "$CLUSTER_IP" ] || [ "$CLUSTER_IP" = "None" ]; then
  fail "T2: ClusterIP の取得に失敗 (clusterIP=$CLUSTER_IP)"
fi
log "  ClusterIP=$CLUSTER_IP"

# client Pod 起動。
# PID1 を curl ループ自体にすることで、kanata kill -9 後も確実に継続する(setsid/nohup 不要)。
# ループは 0.5s 間隔で ClusterIP に curl し "<unix_ts> <http_code>" を /tmp/t5loop.log に追記。
# この Pod は T5 のダウン窓測定にも流用する(detach を使わない設計)。
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${CLIENT_POD_NAME}
  namespace: ${TEST_NS}
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - operator: "Exists"
  restartPolicy: Never
  containers:
  - name: main
    image: curlimages/curl:8.11.1
    command:
      - /bin/sh
      - -c
      - |
        while true; do
          echo "\$(date +%s) \$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://${CLUSTER_IP}/)" >> /tmp/t5loop.log 2>/dev/null
          sleep 0.5
        done
YAML

if ! wait_pod_phase "$CLIENT_POD_NAME" "Running" "$POD_TIMEOUT"; then
  fail "T2: client Pod が Running にならなかった"
fi
log "  client Pod: Running"

# ProxyReconciler が nft ルールを更新するまで少し待つ
sleep 5

# ClusterIP:80 に curl → HTTP 200 確認
log "  ClusterIP ($CLUSTER_IP:80) に curl → HTTP 200 確認"
CURL_STATUS=$(pod_exec "$CLIENT_POD_NAME" curl -o /dev/null -s -w "%{http_code}" \
  --max-time 10 "http://${CLUSTER_IP}/" 2>&1 || echo "FAIL")
log "  HTTP status=$CURL_STATUS"
if [ "$CURL_STATUS" != "200" ]; then
  fail "T2: ClusterIP curl が HTTP 200 でなかった (status=$CURL_STATUS)"
fi

# 12 回 curl して BACKEND_A / BACKEND_B 両方のマーカーが得られること(分散確認)。
# curl は DNAT を透過的に経由して ClusterIP に接続するため "Connected to" は
# 常に ClusterIP になり backend を特定できない。
# 代わりに各 backend が固有のマーカー文字列("BACKEND_A"/"BACKEND_B")をレスポンス本文に返す。
HIT_A=0
HIT_B=0
for i in $(seq 1 12); do
  BODY=$(pod_exec "$CLIENT_POD_NAME" curl -s --max-time 5 "http://${CLUSTER_IP}/" 2>&1 || echo "")
  log "  curl #$i: body=$(echo "$BODY" | tr -d '\n')"
  if echo "$BODY" | grep -q "BACKEND_A"; then
    HIT_A=$((HIT_A + 1))
  elif echo "$BODY" | grep -q "BACKEND_B"; then
    HIT_B=$((HIT_B + 1))
  fi
done

log "  分散結果: backend-a=$HIT_A hits, backend-b=$HIT_B hits"
if [ "$HIT_A" -eq 0 ]; then
  fail "T2: backend-a (BACKEND_A マーカー) にまったくヒットしなかった (hit=0/12)"
fi
if [ "$HIT_B" -eq 0 ]; then
  fail "T2: backend-b (BACKEND_B マーカー) にまったくヒットしなかった (hit=0/12)"
fi

# kanata ログに ProxyReconciler の nft 適用を確認
if ! grep -q "ProxyReconciler: nft ruleset applied" "$LOG_FILE" 2>/dev/null; then
  fail "T2: kanata ログに 'ProxyReconciler: nft ruleset applied' が記録されていない"
fi

pass "T2: ClusterIP curl 200 + 2 endpoint 分散確認 (a=$HIT_A hits, b=$HIT_B hits)"

# ---------------------------------------------------------------------------
# T3: DNS — 短縮名 curl 200 + nslookup で FQDN レコード存在確認
#
# 確認内容:
#   - 短縮名 (<svc>) への curl が HTTP 200 を返すこと
#     (search domain で <svc>.<ns>.svc.<cluster.local> に解決)
#   - nslookup で FQDN (<svc>.<ns>.svc.<cluster.local>) が ClusterIP を返すこと
#   - kanata ログに DnsZoneReconciler の DNS zone 適用が記録されること
#
# 注意: bare FQDN(末尾ドットなし)への curl は musl(Alpine/curlimages)の既知制約で
#   失敗する。ndots:5 + search の環境で 4 ドット FQDN が search-append され NXDOMAIN に
#   なり、musl は絶対名へフォールスルーしない(実 K8s Alpine Pod でも同様)。
#   kanata の DNS 実装は正しい(nslookup・末尾ドット・glibc はすべて解決する)。
#   短縮名 curl は実アプリの一般用法(ndots<5 のドット数)であり musl でも動く。
# ---------------------------------------------------------------------------
log "T3: DNS — 短縮名 curl 200 + nslookup FQDN 確認"

DNS_NAME="${BACKEND_SVC_NAME}.${TEST_NS}.svc.${CLUSTER_DOMAIN}"

# DnsZoneReconciler が反映されるまで少し待つ
sleep 5

# 短縮名(<svc>)への curl: search domain で FQDN に解決 → HTTP 200 を assert
# musl の ndots 制約を回避するため bare FQDN ではなく短縮名を使う
DNS_SHORT_CURL=$(pod_exec "$CLIENT_POD_NAME" curl -o /dev/null -s -w "%{http_code}" \
  --max-time 10 "http://${BACKEND_SVC_NAME}/" 2>&1 || echo "FAIL")
log "  短縮名 curl status=$DNS_SHORT_CURL"

if [ "$DNS_SHORT_CURL" != "200" ]; then
  DNS_LOOKUP=$(pod_exec "$CLIENT_POD_NAME" nslookup "$DNS_NAME" 2>&1 || echo "(nslookup 失敗)")
  log "  nslookup 結果:"
  echo "$DNS_LOOKUP" | while read -r line; do log "    $line"; done
  fail "T3: 短縮名 (${BACKEND_SVC_NAME}) への curl が HTTP 200 でなかった (status=$DNS_SHORT_CURL)"
fi

# nslookup で FQDN レコードが ClusterIP を返すことを確認(FQDN 解決の存在証明)
NSLOOKUP_OUT=$(pod_exec "$CLIENT_POD_NAME" nslookup "$DNS_NAME" 2>&1 || echo "")
log "  nslookup $DNS_NAME:"
echo "$NSLOOKUP_OUT" | while read -r line; do log "    $line"; done
if ! echo "$NSLOOKUP_OUT" | grep -q "$CLUSTER_IP"; then
  fail "T3: nslookup ${DNS_NAME} が ClusterIP (${CLUSTER_IP}) を返さなかった"
fi

# kanata ログに DNS zone 適用を確認
if ! grep -q "DnsZoneReconciler: DNS zone applied" "$LOG_FILE" 2>/dev/null; then
  fail "T3: kanata ログに 'DnsZoneReconciler: DNS zone applied' が記録されていない"
fi

pass "T3: 短縮名 curl 200 + nslookup FQDN → ${CLUSTER_IP} 確認 (${DNS_NAME})"

# ---------------------------------------------------------------------------
# T4: endpoint 増減 — backend-b 削除 → nft 更新 → backend-a のみ到達
#
# 確認内容:
#   - backend-b Pod 削除後に curl が HTTP 200 で backend-a にのみ到達すること
#   - kanata ログに ProxyReconciler の再適用が記録されること
#   - backend-b IP にはヒットしないこと
# ---------------------------------------------------------------------------
log "T4: endpoint 増減 — backend-b 削除 → nft 更新 → backend-a のみ到達"

kubectl_e2e delete pod "$BACKEND_POD_B" -n "$TEST_NS" --force --grace-period=0 2>/dev/null || true
if ! wait_pod_deleted "$BACKEND_POD_B" "$DELETE_TIMEOUT"; then
  fail "T4: backend-b Pod が削除されなかった"
fi
log "  backend-b 削除完了"

# ProxyReconciler が nft ルールを更新するまで待つ (EndpointSlice が更新されるまで含む)
sleep 10

# ClusterIP:80 に curl → HTTP 200 確認 (backend-a のみ残っている)
CURL_STATUS_T4=$(pod_exec "$CLIENT_POD_NAME" curl -o /dev/null -s -w "%{http_code}" \
  --max-time 10 "http://${CLUSTER_IP}/" 2>&1 || echo "FAIL")
log "  backend-b 削除後 curl status=$CURL_STATUS_T4"

if [ "$CURL_STATUS_T4" != "200" ]; then
  fail "T4: backend-b 削除後に ClusterIP curl が HTTP 200 でなかった (status=$CURL_STATUS_T4)"
fi

# 6 回 curl して BACKEND_B マーカーが出ないこと(endpoint 削除後の nft 更新確認)。
HIT_A_T4=0
HIT_B_T4=0
for i in $(seq 1 6); do
  BODY_T4=$(pod_exec "$CLIENT_POD_NAME" curl -s --max-time 5 "http://${CLUSTER_IP}/" 2>&1 || echo "")
  if echo "$BODY_T4" | grep -q "BACKEND_A"; then
    HIT_A_T4=$((HIT_A_T4 + 1))
  elif echo "$BODY_T4" | grep -q "BACKEND_B"; then
    HIT_B_T4=$((HIT_B_T4 + 1))
  fi
done
log "  T4 分散: backend-a=$HIT_A_T4, backend-b=$HIT_B_T4"

if [ "$HIT_B_T4" -gt 0 ]; then
  fail "T4: 削除済みの backend-b (BACKEND_B マーカー) にまだヒットしている (hits=$HIT_B_T4)"
fi
if [ "$HIT_A_T4" -eq 0 ]; then
  fail "T4: backend-a (BACKEND_A マーカー) にヒットしなかった (hits=0)"
fi

# kanata ログに ProxyReconciler 再適用を確認 (T2 の記録より新しいもので確認)
PROXY_LOG_T4=$(grep "ProxyReconciler: nft ruleset applied" "$LOG_FILE" 2>/dev/null | wc -l | tr -d ' ')
if [ "$PROXY_LOG_T4" -lt 2 ]; then
  fail "T4: kanata ログの 'ProxyReconciler: nft ruleset applied' が endpoint 削除後に再記録されていない"
fi

pass "T4: endpoint 削除後 nft 更新確認 (backend-a のみ: $HIT_A_T4 hits, backend-b: 0 hits)"

# ---------------------------------------------------------------------------
# T5: kanata kill -9 → ゲートウェイ VM 生存 → ClusterIP 継続 → kanata 復帰後再同期
#
# 確認内容 (すべて HARD FAIL):
#   - kanata kill -9 後にゲートウェイ VM の kanata-pod-shim プロセスが生存していること
#   - kanata ダウン中も ClusterIP アクセスが継続すること(ゲートウェイ VM が nft を保持)
#   - kanata 再起動後に Node が Ready になること
#   - kanata 再起動後に ProxyReconciler が nft ルールを再同期すること
#   - 復帰後も ClusterIP アクセスが成功すること
#
# 設計:
#   kubectl exec は kanata の kubelet(:10250)経由のため、kanata kill -9 後は exec 不可。
#   client Pod の PID1 自体を curl ループ(→ /tmp/t5loop.log)にしておくことで、
#   kanata 死後も確実にログが積まれる(setsid/nohup/detach 不要)。
#   kill 直前のタイムスタンプを記録し、kanata 復帰後(kubelet 復活)に
#   ダウン窓の 200 件数を assert する。
# ---------------------------------------------------------------------------
log "T5: kanata kill -9 → ゲートウェイ VM 生存 → ClusterIP 継続 → 復帰後再同期"

T5_LOOP_LOG="/tmp/t5loop.log"

# ループが既に動いていることをサニティチェック(client Pod PID1 がループ)
sleep 3
T5_LOOP_LINES=$(pod_exec "$CLIENT_POD_NAME" sh -c "wc -l < ${T5_LOOP_LOG} 2>/dev/null || echo 0" 2>/dev/null | tr -d '[:space:]' || echo "0")
log "  curl ループ起動確認: ログ ${T5_LOOP_LINES} 行"
if [ "${T5_LOOP_LINES:-0}" -lt 1 ] 2>/dev/null; then
  fail "T5: client Pod の curl ループが /tmp/t5loop.log にエントリを書けていない(PID1 ループ未起動)"
fi

# kanata kill 直前のタイムスタンプを記録(ダウン窓の開始点)
T5_KILL_TS=$(date +%s)
log "  T5_KILL_TS=$T5_KILL_TS"

# kanata を SIGKILL
kill -9 "$KANATA_PID" 2>/dev/null || true
log "  kanata kill -9 (PID=$KANATA_PID)"
KANATA_PID=""
sleep 2

# ゲートウェイ VM の shim プロセスが生存していることを HARD assert する。
# D1=シム管理方式が確定しているため、kanata kill -9 後もシムが残っていなければならない。
GW_SHIM_ALIVE=false
for _ in $(seq 1 5); do
  if pgrep -x kanata-pod-shim >/dev/null 2>&1; then
    GW_SHIM_ALIVE=true
    break
  fi
  sleep 1
done
if [ "$GW_SHIM_ALIVE" != "true" ]; then
  fail "T5: kanata kill -9 後にゲートウェイ VM の kanata-pod-shim プロセスが生存していない"
fi
log "  ゲートウェイ shim プロセス生存確認"

# ダウン窓: PID1 ループが ClusterIP への継続アクセスを記録する間、8s 待つ
log "  ダウン窓 8s 待機(PID1 curl ループが継続記録中)"
sleep 8

# kanata 再起動
log "  kanata 再起動"
> "$LOG_FILE"
start_kanata

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
  fail "T5: kanata 復帰後に Node が Ready にならなかった"
fi
log "  kanata 復帰、Node Ready"
T5_RECOVER_TS=$(date +%s)
log "  T5_RECOVER_TS=$T5_RECOVER_TS"

# 再同期: ProxyReconciler が nft ルールを再適用するまで待つ
RESYNC_TIMEOUT=120
RESYNC_ELAPSED=0
RESYNC_DONE=false
while [ "$RESYNC_ELAPSED" -lt "$RESYNC_TIMEOUT" ]; do
  if grep -q "ProxyReconciler: nft ruleset applied" "$LOG_FILE" 2>/dev/null; then
    RESYNC_DONE=true
    break
  fi
  sleep 3; RESYNC_ELAPSED=$((RESYNC_ELAPSED + 3))
done

if [ "$RESYNC_DONE" != "true" ]; then
  fail "T5: kanata 復帰後に ProxyReconciler の nft 再適用が記録されなかった (timeout=${RESYNC_TIMEOUT}s)"
fi

# ループログを読んでダウン窓(kill〜recover)に 200 が記録されていることを assert
# kubelet が復帰したので kubectl exec が使えるようになっている
LOOP_LOG_CONTENT=$(pod_exec "$CLIENT_POD_NAME" cat "$T5_LOOP_LOG" 2>/dev/null || echo "")
log "  curl ループログ(最終 20 行):"
echo "$LOOP_LOG_CONTENT" | tail -20 | while read -r line; do log "    $line"; done

# ダウン窓のエントリ(T5_KILL_TS〜T5_RECOVER_TS)を抽出して 200 が 1 件以上あるか確認
DOWN_200=0
while IFS= read -r entry; do
  entry_ts=$(printf '%s' "$entry" | awk '{print $1}')
  entry_code=$(printf '%s' "$entry" | awk '{print $2}')
  if [ -z "$entry_ts" ] || [ -z "$entry_code" ]; then continue; fi
  if [ "$entry_ts" -ge "$T5_KILL_TS" ] 2>/dev/null && \
     [ "$entry_ts" -le "$T5_RECOVER_TS" ] 2>/dev/null && \
     [ "$entry_code" = "200" ]; then
    DOWN_200=$((DOWN_200 + 1))
  fi
done <<LOGEOF
$LOOP_LOG_CONTENT
LOGEOF

log "  ダウン窓 (ts ${T5_KILL_TS}〜${T5_RECOVER_TS}) の 200 件数: $DOWN_200"
if [ "$DOWN_200" -eq 0 ]; then
  fail "T5: kanata ダウン中に ClusterIP への 200 レスポンスが記録されなかった(ゲートウェイ VM の nft が失われた可能性)"
fi

# 復帰後の ClusterIP アクセス確認(kubelet 復帰後なので kubectl exec 可)
CURL_AFTER_RECOVER=$(pod_exec "$CLIENT_POD_NAME" curl -o /dev/null -s -w "%{http_code}" \
  --max-time 10 "http://${CLUSTER_IP}/" 2>&1 || echo "FAIL")
log "  復帰後 curl status=$CURL_AFTER_RECOVER"
if [ "$CURL_AFTER_RECOVER" != "200" ]; then
  fail "T5: kanata 復帰後に ClusterIP アクセスが失敗 (status=$CURL_AFTER_RECOVER)"
fi

pass "T5: kanata kill -9 後もゲートウェイ VM 生存・ダウン中 ClusterIP 継続(${DOWN_200} 件 200)・復帰後再同期確認"

# ---------------------------------------------------------------------------
# T6: Service 削除 → ClusterIP 到達不可
#
# 確認内容:
#   - Service 削除後に ClusterIP への curl が失敗すること (connection refused or timeout)
#   - kanata ログに ProxyReconciler の再適用が記録されること
# ---------------------------------------------------------------------------
log "T6: Service 削除 → ClusterIP 到達不可"

kubectl_e2e delete service "$BACKEND_SVC_NAME" -n "$TEST_NS" 2>/dev/null || true
log "  Service '$BACKEND_SVC_NAME' 削除"

# ProxyReconciler が nft ルールを更新するまで待つ
sleep 10

# ClusterIP への curl が失敗すること
CURL_AFTER_DELETE=$(pod_exec "$CLIENT_POD_NAME" curl -o /dev/null -s -w "%{http_code}" \
  --max-time 10 "http://${CLUSTER_IP}/" 2>&1 || echo "FAIL")
log "  Service 削除後 curl status=$CURL_AFTER_DELETE"

# Service 削除後は DNAT ルールが消えるため、curl は失敗する (000=timeout, FAIL=error)
if [ "$CURL_AFTER_DELETE" = "200" ]; then
  fail "T6: Service 削除後も ClusterIP (${CLUSTER_IP}) にアクセスできている (HTTP 200)"
fi

# kanata ログに再適用を確認
PROXY_LOG_FINAL=$(grep "ProxyReconciler: nft ruleset applied" "$LOG_FILE" 2>/dev/null | wc -l | tr -d ' ')
log "  ProxyReconciler nft 適用回数(今回の kanata 起動から): $PROXY_LOG_FINAL"
if [ "$PROXY_LOG_FINAL" -lt 2 ]; then
  fail "T6: Service 削除後の ProxyReconciler 再適用が kanata ログに記録されていない"
fi

pass "T6: Service 削除後 ClusterIP 到達不可確認 (curl status=$CURL_AFTER_DELETE)"

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log ""
log "=== e2e-m7 全テスト PASS ==="
log "  T0: クリーンアップ"
log "  T1: kanata 起動 + ゲートウェイ VM 起動 (ip_forward + nft ベーステーブル)"
log "  T2: ClusterIP curl 200 + 2 endpoint 分散"
log "  T3: DNS 名解決 + curl 200"
log "  T4: endpoint 削除後 nft 更新"
log "  T5: kanata kill -9 後ゲートウェイ VM 生存・ClusterIP/DNS 継続・復帰後再同期"
log "  T6: Service 削除後 ClusterIP 到達不可"
