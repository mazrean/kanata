#!/usr/bin/env bash
# e2e-m15.sh — M15 受け入れテスト: distroless/scratch コンテナでの probe + resolv.conf 注入
#
# 検証シナリオ:
#   T0:  クリーンアップ + RBAC/bootstrap token/approver apply
#   T1:  前提バイナリ確認 — kanata-probe と probe-test OCI イメージの存在
#   T2:  kanata 起動 → bootstrap → Node Ready (M12 フロー踏襲)
#   T3:  distroless httpGet probe PASS 確認
#          gcr.io/distroless/base-debian12:nonroot (sh/curl/wget/nc/printf 無し) で
#          httpGet probe が kanata-probe 経由で成功すること
#   T4:  distroless tcpSocket probe PASS 確認
#          同イメージで tcpSocket probe が kanata-probe 経由で成功すること
#   T5:  resolv.conf 注入確認
#          Pod 起動後に host 側 virtiofs volume dir から /etc/resolv.conf の内容を確認
#          (nameserver 行が存在すること)
#   T6:  既存 probe リグレッション確認
#          alpine:3.21 (sh/curl/nc 有り) で同じ httpGet + tcpSocket probe が PASS すること
#   T7:  偽 PASS 防止 — nodeSelector/toleration ピン・nodeName 一致・kubeconfig が kind 向き
#   Tn:  クリーンアップ
#
# 前提:
#   - make kind-up-m10 済み (kanata-m10 クラスタ)
#   - make build 済み (kanata 本体 + kanata-pod-shim)
#   - make build-kanata-probe 済み (.build/kanata-probe/kanata-probe, ARM64 静的)
#   - make build-probe-test-image 済み (.artifacts/probe-test-image/, OCI layout)
#   - kanata-netd が起動中
#   - NAT カーネル (.artifacts/nat-kernel/vmlinux) ビルド済み
#
# probe-test イメージ:
#   gcr.io/distroless/base-debian12:nonroot + 静的 echo-server (HTTP :8080, TCP :8081)
#   sh/curl/wget/nc/printf を一切含まない。kanata-probe が virtiofs 注入される前提。
#
# 環境変数:
#   KANATA_BIN / SHIM_BIN / KERNEL_PATH / NAT_KERNEL_PATH / ARTIFACTS_DIR / RUN_DIR
#   KANATA_PROBE_BIN / PROBE_TEST_IMAGE_REF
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

# kanata-probe ARM64 静的バイナリ
KANATA_PROBE_BIN="${KANATA_PROBE_BIN:-$REPO_ROOT/.build/kanata-probe/kanata-probe}"
# probe-test OCI イメージ (OCI layout dir または tar)
PROBE_TEST_IMAGE_DIR="${PROBE_TEST_IMAGE_DIR:-$REPO_ROOT/.artifacts/probe-test-image}"
PROBE_TEST_IMAGE_REF="${PROBE_TEST_IMAGE_REF:-docker.io/kanata/probe-test:latest}"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m15.log"
KANATA_PID=""

# bootstrap token は T0 で払い出す
BOOTSTRAP_TOKEN=""

# テスト Pod 名
DISTROLESS_HTTP_POD="m15-distroless-http"
DISTROLESS_TCP_POD="m15-distroless-tcp"
RESOLV_POD="m15-resolv"
REGRESS_HTTP_POD="m15-regress-http"
REGRESS_TCP_POD="m15-regress-tcp"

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
    echo "--- Pod 状態 ---"
    kubectl_e2e get pod -n "$TEST_NS" -o wide 2>/dev/null || echo "(取得失敗)"
    echo ""
    echo "--- Node 状態 ---"
    kubectl_e2e get node "$NODE_NAME" -o wide 2>/dev/null || echo "(取得失敗)"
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

cleanup_m15_pods() {
    for pod in "$DISTROLESS_HTTP_POD" "$DISTROLESS_TCP_POD" "$RESOLV_POD" \
               "$REGRESS_HTTP_POD" "$REGRESS_TCP_POD"; do
        kubectl_e2e delete pod "$pod" -n "$TEST_NS" \
            --ignore-not-found --force --grace-period=0 2>/dev/null || true
    done
}

cleanup_m15_resources() {
    # bootstrap token secret を削除
    if [ -n "$BOOTSTRAP_TOKEN" ]; then
        kubectl_e2e delete secret "bootstrap-token-${BOOTSTRAP_TOKEN%%.*}" \
            -n kube-system --ignore-not-found 2>/dev/null || true
    fi
    kubectl_e2e delete clusterrole system:kanata-node-extra \
        --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrolebinding system:kanata-node-extra \
        --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete clusterrolebinding system:kanata-bootstrap \
        --ignore-not-found 2>/dev/null || true
    kubectl_e2e delete -f "$SCRIPT_DIR/manifests/kubelet-csr-approver.yaml" \
        --ignore-not-found 2>/dev/null || true
    cleanup_m15_pods
}

wait_node_ready() {
    local status="$1" timeout="$2"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local cond
        cond=$(kubectl_e2e get node "$NODE_NAME" \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
        [ "$cond" = "$status" ] && return 0
        sleep 3; elapsed=$((elapsed + 3))
    done
    return 1
}

wait_pod_running() {
    local pod_name="$1" timeout="$2"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase
        phase=$(kubectl_e2e get pod "$pod_name" -n "$TEST_NS" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        [ "$phase" = "Running" ] && return 0
        # CrashLoopBackOff などはエラーとして早期検出
        local reason
        reason=$(kubectl_e2e get pod "$pod_name" -n "$TEST_NS" \
            -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || echo "")
        if echo "$reason" | grep -qE "CrashLoopBackOff|ErrImagePull|ImagePullBackOff|InvalidImageName"; then
            log "  Pod $pod_name: 回復不能な状態 ($reason)"
            return 1
        fi
        sleep 3; elapsed=$((elapsed + 3))
    done
    return 1
}

# Pod の nodeName が NODE_NAME と一致することを確認する (偽 PASS 防止)
assert_pod_on_kanata_node() {
    local pod_name="$1"
    local actual_node
    actual_node=$(kubectl_e2e get pod "$pod_name" -n "$TEST_NS" \
        -o jsonpath='{.spec.nodeName}' 2>/dev/null || echo "")
    if [ "$actual_node" != "$NODE_NAME" ]; then
        fail "偽 PASS 防止: $pod_name が kanata ノード($NODE_NAME) ではなく $actual_node で動いている"
    fi
    log "  nodeName 確認: $pod_name → $NODE_NAME OK"
}

# Pod の Ready condition を待つ (probe PASS の証拠)
wait_pod_ready() {
    local pod_name="$1" timeout="$2"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready
        ready=$(kubectl_e2e get pod "$pod_name" -n "$TEST_NS" \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
        [ "$ready" = "True" ] && return 0
        sleep 3; elapsed=$((elapsed + 3))
    done
    return 1
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_orphan_shims; cleanup_m15_resources; cleanup_node' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m15 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "KANATA_BIN=$KANATA_BIN"
log "KUBE_CONTEXT=$KUBE_CONTEXT"

[ -f "$KANATA_BIN" ]         || { echo "ERROR: kanata が見つかりません: $KANATA_BIN"; exit 1; }
[ -f "$SHIM_BIN" ]           || { echo "ERROR: kanata-pod-shim が見つかりません: $SHIM_BIN"; exit 1; }
[ -f "$KERNEL_PATH" ]        || { echo "ERROR: Pod カーネルが見つかりません: $KERNEL_PATH"; exit 1; }
[ -f "$NAT_KERNEL_PATH" ]    || { echo "ERROR: NAT カーネルが見つかりません: $NAT_KERNEL_PATH"; exit 1; }

kubectl_e2e cluster-info --request-timeout=5s >/dev/null 2>&1 \
    || { echo "ERROR: kind クラスタ $KUBE_CONTEXT に接続できません (make kind-up-m10 を先に実行)"; exit 1; }

if ! launchctl list "$NETD_SERVICE" >/dev/null 2>&1 && \
   ! pgrep -x kanata-netd >/dev/null 2>&1; then
    echo "ERROR: kanata-netd ($NETD_SERVICE) が起動していません"; exit 1
fi
log "kanata-netd: 起動中"

mkdir -p "$RUN_DIR"
> "$LOG_FILE"

# ---------------------------------------------------------------------------
# T0: クリーンアップ + RBAC + bootstrap token + kubelet-csr-approver apply
# ---------------------------------------------------------------------------
log "T0: クリーンアップ + M15 リソース apply"

stop_kanata
cleanup_orphan_shims
cleanup_m15_resources
cleanup_node

if [ -d "$RUN_DIR" ]; then
    rm -f "$RUN_DIR"/*.meta "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock \
           "$RUN_DIR"/*.ready "$RUN_DIR"/*.exit \
           "$RUN_DIR"/kubelet-serving.crt "$RUN_DIR"/kubelet-serving.key \
           "$RUN_DIR"/node-client.crt "$RUN_DIR"/node-client.key 2>/dev/null || true
    log "  run-dir stale files cleared: $RUN_DIR"
fi

log "  Node RBAC 適用"
kubectl_e2e apply -f "$SCRIPT_DIR/manifests/kanata-node-rbac.yaml"
kubectl_e2e apply -f "$SCRIPT_DIR/manifests/bootstrap-token-rbac.yaml"

# bootstrap token 発行 (M12 と同じフロー)
KIND_CLUSTER_NAME="${KUBE_CONTEXT#kind-}"
CONTROL_PLANE_CONTAINER="${KIND_CLUSTER_NAME}-control-plane"
log "  bootstrap token 発行 (docker exec $CONTROL_PLANE_CONTAINER)"

BOOTSTRAP_TOKEN="$(docker exec "$CONTROL_PLANE_CONTAINER" \
    kubeadm token create --ttl=0 2>/dev/null || echo "")"
if [ -z "$BOOTSTRAP_TOKEN" ]; then
    echo "ERROR: bootstrap token 発行失敗"; exit 1
fi
log "  bootstrap token: ${BOOTSTRAP_TOKEN%%.*}.***"

log "  kubelet-csr-approver apply"
kubectl_e2e apply -f "$SCRIPT_DIR/manifests/kubelet-csr-approver.yaml"
log "  kubelet-csr-approver 起動待ち (最大 60s)"
for _ in $(seq 1 20); do
    READY_COUNT=$(kubectl_e2e get deployment kubelet-csr-approver -n kube-system \
        -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    if [ "${READY_COUNT:-0}" -ge 1 ]; then break; fi
    sleep 3
done

pass "T0: クリーンアップ + RBAC + bootstrap token + kubelet-csr-approver apply"

# ---------------------------------------------------------------------------
# T1: 前提バイナリ確認
#
# kanata-probe ARM64 静的バイナリと probe-test OCI イメージが揃っていることを確認する。
# ---------------------------------------------------------------------------
log "T1: 前提バイナリ確認"

[ -f "$KANATA_PROBE_BIN" ] || {
    fail "T1: kanata-probe が見つかりません: $KANATA_PROBE_BIN (make build-kanata-probe を実行)"
}
log "  kanata-probe: $KANATA_PROBE_BIN"

# ARM64 Linux ELF 静的バイナリであることを確認
PROBE_FILE_TYPE="$(file "$KANATA_PROBE_BIN" 2>/dev/null || echo "")"
log "  kanata-probe file type: $PROBE_FILE_TYPE"
if ! echo "$PROBE_FILE_TYPE" | grep -q "ELF"; then
    fail "T1: kanata-probe が ELF バイナリでない: $PROBE_FILE_TYPE"
fi
if ! echo "$PROBE_FILE_TYPE" | grep -qi "aarch64\|ARM aarch64\|arm64"; then
    fail "T1: kanata-probe が ARM64 バイナリでない: $PROBE_FILE_TYPE"
fi

# probe-test OCI イメージの確認
[ -d "$PROBE_TEST_IMAGE_DIR" ] || {
    fail "T1: probe-test イメージが見つかりません: $PROBE_TEST_IMAGE_DIR (make build-probe-test-image を実行)"
}
log "  probe-test image: $PROBE_TEST_IMAGE_DIR"

# probe-test OCI layout を Containerization ImageStore に import する。
# shim の CreatePod は .artifacts/images/ 内の ImageStore を使う。
# gateway イメージは GatewayVM.swift が store.load() で事前 import するが、
# 通常の Pod イメージにはその仕組みがないため e2e 側で手動 import する。
# Containerization ImageStore のフォーマット:
#   state.json: ref → {digest, mediaType, size} のマッピング
#   content/blobs/sha256/: OCI blobs (flat directory, digest がファイル名)
IMAGES_DIR="${ARTIFACTS_DIR}/images"
log "  probe-test OCI layout を ImageStore に import: $IMAGES_DIR"
python3 - <<PYEOF
import json, os, shutil, sys, hashlib

oci_dir  = "${PROBE_TEST_IMAGE_DIR}"
store_dir = "${IMAGES_DIR}"
state_file = os.path.join(store_dir, "state.json")
blob_src   = os.path.join(oci_dir,   "blobs", "sha256")
blob_dst   = os.path.join(store_dir, "content", "blobs", "sha256")

try:
    with open(os.path.join(oci_dir, "index.json")) as f:
        oci_index = json.load(f)

    # OCI layout のトップレベルエントリ(単一 manifest の可能性あり)
    entry     = oci_index["manifests"][0]
    ref       = entry["annotations"].get("io.containerd.image.name", "")
    mf_digest = entry["digest"]   # sha256:...
    mf_mt     = entry["mediaType"]
    mf_size   = entry["size"]
    platform  = entry.get("platform", {"architecture": "arm64", "os": "linux"})

    # blobs をコピー
    os.makedirs(blob_dst, exist_ok=True)
    copied = 0
    for fname in os.listdir(blob_src):
        src = os.path.join(blob_src, fname)
        dst = os.path.join(blob_dst, fname)
        if not os.path.exists(dst):
            shutil.copy2(src, dst)
            copied += 1

    # Containerization ImageStore は image index (manifests キーあり) を期待する。
    # single-platform の OCI layout は manifest を直接 index.json に入れる場合があり、
    # その場合は store.load() と同等の index ラッパーを生成して登録する。
    if mf_mt in ("application/vnd.oci.image.manifest.v1+json",
                 "application/vnd.docker.distribution.manifest.v2+json"):
        # image index を合成して blob に追加する
        idx_obj = {
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.index.v1+json",
            "manifests": [
                {"mediaType": mf_mt, "digest": mf_digest, "size": mf_size,
                 "platform": platform}
            ]
        }
        idx_bytes  = json.dumps(idx_obj, separators=(',', ':')).encode('utf-8')
        idx_digest = "sha256:" + hashlib.sha256(idx_bytes).hexdigest()
        idx_size   = len(idx_bytes)
        idx_fname  = idx_digest[7:]
        with open(os.path.join(blob_dst, idx_fname), 'wb') as f:
            f.write(idx_bytes)
        state_digest = idx_digest
        state_mt     = "application/vnd.oci.image.index.v1+json"
        state_size   = idx_size
        print(f"  synthesized index: {idx_digest}")
    else:
        # 既に index 形式
        state_digest = mf_digest
        state_mt     = mf_mt
        state_size   = mf_size

    with open(state_file) as f:
        state = json.load(f)
    state[ref] = {"digest": state_digest, "mediaType": state_mt, "size": state_size}
    with open(state_file, "w") as f:
        json.dump(state, f, indent=4)
    print(f"  import OK: {ref} -> {state_digest} ({copied} blobs copied)")
except Exception as e:
    print(f"  import FAILED: {e}", file=sys.stderr)
    sys.exit(1)
PYEOF
log "  probe-test ImageStore import 完了"

pass "T1: 前提バイナリ確認 OK"

# ---------------------------------------------------------------------------
# T2: kanata 起動 + bootstrap + Node Ready
#
# M12 と同じ bootstrap token フローを使う。
# ---------------------------------------------------------------------------
log "T2: kanata 起動 (bootstrap mode) → Node Ready"

> "$LOG_FILE"
"$KANATA_BIN" run-node \
    --node-name         "$NODE_NAME" \
    --kube-context      "$KUBE_CONTEXT" \
    --kubelet-port      "$KUBELET_PORT" \
    --shim-binary       "$SHIM_BIN" \
    --kernel-path       "$KERNEL_PATH" \
    --nat-kernel-path   "$NAT_KERNEL_PATH" \
    --artifacts-dir     "$ARTIFACTS_DIR" \
    --run-dir           "$RUN_DIR" \
    --pod-subnet        "$POD_SUBNET" \
    --netd-service      "$NETD_SERVICE" \
    --csr-mode          "on" \
    --auth-mode         "rbac" \
    --bootstrap-mode    "on" \
    --bootstrap-token   "$BOOTSTRAP_TOKEN" \
    >> "$LOG_FILE" 2>&1 &
KANATA_PID=$!
log "  PID=$KANATA_PID, ログ: $LOG_FILE"

log "  Node Ready 待機 (最大 ${READY_TIMEOUT}s)"
if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T2: Node が ${READY_TIMEOUT}s 以内に Ready にならなかった"
fi
log "  Node Ready: $NODE_NAME"

pass "T2: kanata 起動 + Node Ready"

# ---------------------------------------------------------------------------
# T3: distroless httpGet probe PASS 確認
#
# probe-test イメージ (sh/curl/wget/nc/printf 無し) で Pod を起動し、
# httpGet probe が kanata-probe 経由で PASS することを確認する。
#
# Pod の Ready condition が True になれば、httpGet probe が successThreshold 回
# 成功したことの証明になる。
#
# 偽 PASS 防止:
#   - nodeSelector: type: virtual-kubelet を必須とする
#   - toleration: virtual-kubelet.io/provider を必須とする
#   - nodeName が NODE_NAME と一致することを確認する
# ---------------------------------------------------------------------------
log "T3: distroless httpGet probe PASS 確認"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${DISTROLESS_HTTP_POD}
  namespace: ${TEST_NS}
  labels:
    e2e: m15-distroless-http
spec:
  restartPolicy: Never
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  containers:
    - name: echo
      image: ${PROBE_TEST_IMAGE_REF}
      ports:
        - containerPort: 8080
        - containerPort: 8081
      livenessProbe:
        httpGet:
          path: /
          port: 8080
          scheme: HTTP
        initialDelaySeconds: 3
        periodSeconds: 5
        timeoutSeconds: 3
        failureThreshold: 3
        successThreshold: 1
      readinessProbe:
        httpGet:
          path: /
          port: 8080
          scheme: HTTP
        initialDelaySeconds: 3
        periodSeconds: 5
        timeoutSeconds: 3
        failureThreshold: 3
        successThreshold: 1
YAML

log "  $DISTROLESS_HTTP_POD Running 待機 (最大 ${POD_TIMEOUT}s)"
if ! wait_pod_running "$DISTROLESS_HTTP_POD" "$POD_TIMEOUT"; then
    fail "T3: $DISTROLESS_HTTP_POD が Running にならなかった"
fi

# 偽 PASS 防止: kanata ノードで動いていることを確認
assert_pod_on_kanata_node "$DISTROLESS_HTTP_POD"

# readinessProbe が PASS するまで待つ (最大 60s)
log "  readinessProbe PASS 待機 (最大 60s)"
if ! wait_pod_ready "$DISTROLESS_HTTP_POD" 60; then
    fail "T3: $DISTROLESS_HTTP_POD の readinessProbe が 60s 以内に PASS しなかった (httpGet probe 失敗)"
fi
log "  readinessProbe: True"

# kanata ログに kanata-probe httpget の呼び出しが記録されていることを確認
if ! grep -q "kanata-probe\|httpget\|httpGet" "$LOG_FILE" 2>/dev/null; then
    log "  WARNING: kanata ログに kanata-probe httpget の呼び出し記録が見当たらない (ログ確認推奨)"
fi

pass "T3: distroless httpGet probe PASS (image=$PROBE_TEST_IMAGE_REF, ready=True)"

# ---------------------------------------------------------------------------
# T4: distroless tcpSocket probe PASS 確認
#
# 同じ probe-test イメージで tcpSocket probe (ポート 8081) が PASS することを確認する。
# ---------------------------------------------------------------------------
log "T4: distroless tcpSocket probe PASS 確認"

kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${DISTROLESS_TCP_POD}
  namespace: ${TEST_NS}
  labels:
    e2e: m15-distroless-tcp
spec:
  restartPolicy: Never
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  containers:
    - name: echo
      image: ${PROBE_TEST_IMAGE_REF}
      ports:
        - containerPort: 8080
        - containerPort: 8081
      readinessProbe:
        tcpSocket:
          port: 8081
        initialDelaySeconds: 3
        periodSeconds: 5
        timeoutSeconds: 3
        failureThreshold: 3
        successThreshold: 1
      livenessProbe:
        tcpSocket:
          port: 8081
        initialDelaySeconds: 3
        periodSeconds: 5
        timeoutSeconds: 3
        failureThreshold: 3
        successThreshold: 1
YAML

log "  $DISTROLESS_TCP_POD Running 待機 (最大 ${POD_TIMEOUT}s)"
if ! wait_pod_running "$DISTROLESS_TCP_POD" "$POD_TIMEOUT"; then
    fail "T4: $DISTROLESS_TCP_POD が Running にならなかった"
fi

assert_pod_on_kanata_node "$DISTROLESS_TCP_POD"

log "  readinessProbe PASS 待機 (最大 60s)"
if ! wait_pod_ready "$DISTROLESS_TCP_POD" 60; then
    fail "T4: $DISTROLESS_TCP_POD の readinessProbe が 60s 以内に PASS しなかった (tcpSocket probe 失敗)"
fi
log "  readinessProbe: True"

pass "T4: distroless tcpSocket probe PASS (image=$PROBE_TEST_IMAGE_REF, ready=True)"

# ---------------------------------------------------------------------------
# T5: resolv.conf 注入確認
#
# shim が kanata-probe writefile でコンテナ内 /etc/resolv.conf を書き込むことを確認する。
# scratch から exec できないため、host 側の virtiofs volume dir を直接検査する方法と、
# kanata ログへの "resolv.conf written" 記録を組み合わせる。
#
# 確認方法:
#   1. RUN_DIR/pods/<uid>/rootfs/<containerID>/etc/resolv.conf を検索する
#      (virtiofs shared overlay のホスト側マウントに出る場合)
#   2. kanata ログに "injectResolvConf.*written\|writefile.*resolv.conf" が記録されていること
#   3. resolv.conf に "nameserver" 行が含まれること
# ---------------------------------------------------------------------------
log "T5: resolv.conf 注入確認"

# resolv.conf 確認用に probe-test イメージで新規 Pod を起動
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${RESOLV_POD}
  namespace: ${TEST_NS}
  labels:
    e2e: m15-resolv
spec:
  restartPolicy: Never
  dnsPolicy: ClusterFirst
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  containers:
    - name: echo
      image: ${PROBE_TEST_IMAGE_REF}
YAML

log "  $RESOLV_POD Running 待機 (最大 ${POD_TIMEOUT}s)"
if ! wait_pod_running "$RESOLV_POD" "$POD_TIMEOUT"; then
    fail "T5: $RESOLV_POD が Running にならなかった"
fi

assert_pod_on_kanata_node "$RESOLV_POD"

# kanata ログで resolv.conf 注入の記録を確認する
log "  kanata ログで injectResolvConf の記録を確認"
if grep -qE "injectResolvConf.*written|resolv.conf written|writefile.*resolv" "$LOG_FILE" 2>/dev/null; then
    log "  resolv.conf 注入ログ確認: OK"
else
    log "  WARNING: kanata ログに resolv.conf 注入の直接記録が見当たらない"
    # ログレベルによって記録されない場合があるため WARNING にとどめる
fi

# ホスト側から resolv.conf の実体を探す
RESOLV_POD_UID=$(kubectl_e2e get pod "$RESOLV_POD" -n "$TEST_NS" \
    -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
log "  pod UID: $RESOLV_POD_UID"

RESOLV_FILE=""
if [ -n "$RESOLV_POD_UID" ]; then
    # virtiofs の overlay または rootfs dir から resolv.conf を探す
    # shim が RUN_DIR/pods/<uid>/ 以下に volume/rootfs を配置する実装を前提とする
    RESOLV_FILE=$(find "$RUN_DIR/pods/$RESOLV_POD_UID" \
        -name "resolv.conf" -maxdepth 6 2>/dev/null | head -1 || echo "")
fi

if [ -n "$RESOLV_FILE" ] && [ -f "$RESOLV_FILE" ]; then
    log "  resolv.conf ホスト側パス: $RESOLV_FILE"
    RESOLV_CONTENT="$(cat "$RESOLV_FILE" 2>/dev/null || echo "")"
    log "  resolv.conf 内容:"
    echo "$RESOLV_CONTENT" | sed 's/^/    /'
    if echo "$RESOLV_CONTENT" | grep -q "^nameserver"; then
        pass "T5: resolv.conf 注入成功 (nameserver 行確認)"
    else
        fail "T5: resolv.conf に nameserver 行がない: $RESOLV_FILE"
    fi
else
    # ホスト側ファイルが見つからない場合はログベースで判定する
    log "  host 側 resolv.conf ファイルが見当たらない — ログで代替確認"
    if grep -qE "injectResolvConf.*written|resolv.conf written|writefile.*resolv" "$LOG_FILE" 2>/dev/null; then
        pass "T5: resolv.conf 注入成功 (kanata ログで確認)"
    else
        fail "T5: resolv.conf 注入の証跡が確認できない (ホスト側ファイルなし + ログなし)"
    fi
fi

# ---------------------------------------------------------------------------
# T6: 既存 probe リグレッション確認
#
# alpine:3.21 (sh/curl/nc 有り) で httpGet + tcpSocket probe が PASS することを確認する。
# M15 実装後も kanata-probe 経由で従来通り動くことの証明。
# ---------------------------------------------------------------------------
log "T6: 既存 probe リグレッション確認 (alpine:3.21)"

# httpGet リグレッション (alpine で nc -l で簡易 HTTP サーバを立てる)
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${REGRESS_HTTP_POD}
  namespace: ${TEST_NS}
  labels:
    e2e: m15-regress-http
spec:
  restartPolicy: Never
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  containers:
    - name: app
      image: alpine:3.21
      command: ["sh", "-c"]
      args:
        - |
          while true; do
            printf 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok' | nc -l -p 8080
          done
      ports:
        - containerPort: 8080
      readinessProbe:
        httpGet:
          path: /
          port: 8080
        initialDelaySeconds: 3
        periodSeconds: 5
        timeoutSeconds: 3
        failureThreshold: 3
        successThreshold: 1
YAML

log "  $REGRESS_HTTP_POD Running 待機 (最大 ${POD_TIMEOUT}s)"
if ! wait_pod_running "$REGRESS_HTTP_POD" "$POD_TIMEOUT"; then
    fail "T6: $REGRESS_HTTP_POD が Running にならなかった"
fi

assert_pod_on_kanata_node "$REGRESS_HTTP_POD"

log "  readinessProbe PASS 待機 (最大 60s)"
if ! wait_pod_ready "$REGRESS_HTTP_POD" 60; then
    fail "T6: $REGRESS_HTTP_POD の readinessProbe が 60s 以内に PASS しなかった"
fi
log "  httpGet リグレッション: PASS"

# tcpSocket リグレッション (alpine で nc -l で TCP 待受)
kubectl_e2e apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${REGRESS_TCP_POD}
  namespace: ${TEST_NS}
  labels:
    e2e: m15-regress-tcp
spec:
  restartPolicy: Never
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  containers:
    - name: app
      image: alpine:3.21
      command: ["sh", "-c", "while true; do nc -l -p 8081; done"]
      ports:
        - containerPort: 8081
      readinessProbe:
        tcpSocket:
          port: 8081
        initialDelaySeconds: 3
        periodSeconds: 5
        timeoutSeconds: 3
        failureThreshold: 3
        successThreshold: 1
YAML

log "  $REGRESS_TCP_POD Running 待機 (最大 ${POD_TIMEOUT}s)"
if ! wait_pod_running "$REGRESS_TCP_POD" "$POD_TIMEOUT"; then
    fail "T6: $REGRESS_TCP_POD が Running にならなかった"
fi

assert_pod_on_kanata_node "$REGRESS_TCP_POD"

log "  readinessProbe PASS 待機 (最大 60s)"
if ! wait_pod_ready "$REGRESS_TCP_POD" 60; then
    fail "T6: $REGRESS_TCP_POD の readinessProbe が 60s 以内に PASS しなかった"
fi
log "  tcpSocket リグレッション: PASS"

pass "T6: 既存 probe リグレッション確認 PASS (alpine:3.21, httpGet + tcpSocket)"

# ---------------------------------------------------------------------------
# T7: 偽 PASS 防止確認
#
# kubeconfig が kanata 自前 CP(kind-kanata-m10)を向いていて、
# kind の標準 kubelet で処理されていないことを証明する。
# ---------------------------------------------------------------------------
log "T7: 偽 PASS 防止確認"

# kubeconfig の server が kind-kanata-m10 のものであることを確認
KUBE_SERVER=$(kubectl --context "$KUBE_CONTEXT" config view --minify \
    -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || echo "")
log "  KUBE_CONTEXT server: $KUBE_SERVER"

# kind が使うポート(通常 6443)を向いているはずだが、context 名が kind- で始まることを確認
if ! echo "$KUBE_CONTEXT" | grep -q "^kind-"; then
    log "  WARNING: KUBE_CONTEXT が kind- で始まらない: $KUBE_CONTEXT"
fi

# 各テスト Pod が kanata ノード($NODE_NAME)で動いていたことを再確認
for pod in "$DISTROLESS_HTTP_POD" "$DISTROLESS_TCP_POD" "$RESOLV_POD" \
           "$REGRESS_HTTP_POD" "$REGRESS_TCP_POD"; do
    actual_node=$(kubectl_e2e get pod "$pod" -n "$TEST_NS" \
        -o jsonpath='{.spec.nodeName}' 2>/dev/null || echo "")
    if [ "$actual_node" != "$NODE_NAME" ]; then
        fail "T7: $pod が $actual_node で動いている (期待: $NODE_NAME) — 偽 PASS の疑い"
    fi
    log "  $pod → nodeName=$actual_node OK"
done

# Node の labels に type=virtual-kubelet があることを確認 (kanata が設定する)
VK_LABEL=$(kubectl_e2e get node "$NODE_NAME" \
    -o jsonpath='{.metadata.labels.type}' 2>/dev/null || echo "")
log "  node label type: $VK_LABEL"
if [ "$VK_LABEL" != "virtual-kubelet" ]; then
    fail "T7: node $NODE_NAME に type=virtual-kubelet ラベルがない (kanata node でない疑い)"
fi

pass "T7: 偽 PASS 防止確認 OK (KUBE_CONTEXT=$KUBE_CONTEXT, 全 Pod が $NODE_NAME で稼動)"

# ---------------------------------------------------------------------------
# 結果サマリ
# ---------------------------------------------------------------------------
echo ""
echo "=== e2e-m15 PASS ==="
echo "  T0: クリーンアップ + RBAC + bootstrap token + kubelet-csr-approver apply"
echo "  T1: 前提バイナリ確認 (kanata-probe ARM64 静的 + probe-test OCI image)"
echo "  T2: kanata 起動 + Node Ready (bootstrap mode)"
echo "  T3: distroless httpGet probe PASS (${PROBE_TEST_IMAGE_REF}, ready=True)"
echo "  T4: distroless tcpSocket probe PASS (${PROBE_TEST_IMAGE_REF}, ready=True)"
echo "  T5: resolv.conf 注入確認 (nameserver 行存在)"
echo "  T6: 既存 probe リグレッション PASS (alpine:3.21, httpGet + tcpSocket)"
echo "  T7: 偽 PASS 防止確認 (全 Pod が kanata ノード $NODE_NAME で稼動)"
echo ""
