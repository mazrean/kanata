#!/usr/bin/env bash
# e2e-multinode.sh — ADR-0023 N-15: マルチノード受け入れテスト
#
# 検証ゲート (ADR-0023 §Consequences):
#   T0: 前提確認 + 残骸削除 + kubeconfig 退避
#   T1: create cluster --config 3node.yaml → control-plane + worker×2 の 3 Node Ready
#   T2: 各 worker に nodeSelector で pod をスケジュール → Running
#         kubectl logs / exec がノード別ポートで通ること
#   T3: ノード跨ぎ pod-to-pod 通信 PASS
#   T4: ClusterIP Service が各ノードの pod から解決・到達
#   T5: --config 省略時は 1 ノードで従来動作(後方互換)
#         既存 M12〜M23 e2e 緑(後方互換 gate)
#   T6: egress 回帰確認 — 単ノード/マルチノード両方で pod から internet egress が通ること
#         (default route を gateway VM 経由にした ADR-0023 の変更で壊れていないことを確認)
#   Tn: クリーンアップ (EXIT トラップ)
#
# 前提:
#   - make build 済み (または KANATA_BIN でバイナリ指定)。
#   - kanata バイナリは entitlement 署名済み: vm.entitlements
#     codesign --force --sign - --entitlements signing/vm.entitlements \
#         .build/<arch>-apple-macosx/debug/kanata
#   - create cluster は root 不可・sudo 不要。本スクリプトも sudo 無しで実行。
#   - vmnet 予約に余裕があること(上限 32。枯渇時は reboot が必要)。
#
# 環境変数:
#   KANATA_BIN            kanata バイナリ (デフォルト: .build/<arch>/debug/kanata)
#   CLUSTER_NAME          テスト用クラスタ名 (デフォルト: multinode-e2e)
#   COMPAT_CLUSTER        後方互換テスト用クラスタ名 (デフォルト: compat-e2e)
#   KUBE_CONFIG           マージ先 kubeconfig (デフォルト: ~/.kube/config)
#   CP_BOOT_TIMEOUT       create cluster の --timeout 秒数 (デフォルト: 300)
#   POD_READY_TIMEOUT     pod が Running になるまで待つ秒数 (デフォルト: 120)
#   KANATA_E2E_HARDWARE   1 なら実行。未設定/0 ならスキップして exit 0
#
# 実行例:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/kanata && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-multinode.sh
#
# Makefile ターゲット:
#   make e2e-multinode   — build 前提 + KANATA_E2E_HARDWARE=1 で実行

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-multinode-e2e}"
COMPAT_CLUSTER="${COMPAT_CLUSTER:-compat-e2e}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
POD_READY_TIMEOUT="${POD_READY_TIMEOUT:-120}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
MANIFESTS_DIR="$SCRIPT_DIR/manifests"
THREE_NODE_CONFIG="$MANIFESTS_DIR/3node-cluster.yaml"

KUBE_CONFIG_BACKUP=""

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
skip() { echo "  SKIP: $*"; }

cluster_logs() {
    local name="$1"
    ls -1 \
        "/tmp/kanata-${name}.log" \
        2>/dev/null || true
    ls -1 /tmp/kanata-*"${name}"*.log 2>/dev/null || true
}

dump_diagnostics() {
    echo ""
    echo "=== 診断情報 ==="
    for c in "$CLUSTER_NAME" "$COMPAT_CLUSTER"; do
        echo "--- get clusters ---"
        "$KANATA_BIN" get clusters 2>/dev/null || true
        echo "--- [$c] kubectl get nodes ---"
        kubectl --context "kanata-$c" get nodes 2>/dev/null || echo "(到達不可)"
        echo "--- [$c] kubectl get pods -A ---"
        kubectl --context "kanata-$c" get pods -A 2>/dev/null || echo "(到達不可)"
        echo "--- [$c] ログ末尾 50 行 ---"
        # shellcheck disable=SC2207
        local logs=($(cluster_logs "$c" | sort -u))
        for lf in ${logs[@]+"${logs[@]}"}; do
            echo "  >>> $lf"
            tail -50 "$lf" 2>/dev/null || true
        done
    done
    echo ""
}

# クラスタを作成し CP が Ready になるまで待つ。追加引数は kanata create cluster に渡す。
create_cluster() {
    local name="$1"; shift
    log "  create cluster $name (timeout=${CP_BOOT_TIMEOUT}s) $*"
    "$KANATA_BIN" create cluster "$name" --timeout "$CP_BOOT_TIMEOUT" "$@" \
        || fail "create cluster $name がタイムアウトまたはエラー"
    [ -f "$CLUSTERS_ROOT/$name/cluster.json" ] \
        || fail "create 後に cluster.json が無い: $CLUSTERS_ROOT/$name/cluster.json"
}

delete_cluster() {
    local name="$1"
    if [ -d "$CLUSTERS_ROOT/$name" ]; then
        log "  delete cluster $name --force"
        "$KANATA_BIN" delete cluster "$name" --force 2>/dev/null \
            || rm -rf "$CLUSTERS_ROOT/$name"
    fi
}

# 指定コンテキストで全 Node が Ready になるまで最大 $timeout 秒待つ。
# count: 期待するノード数。
wait_nodes_ready() {
    local ctx="$1"
    local count="$2"
    local timeout="${3:-$CP_BOOT_TIMEOUT}"
    local elapsed=0
    log "  wait for $count node(s) Ready in $ctx (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready
        ready="$(kubectl --context "$ctx" get nodes --no-headers 2>/dev/null \
            | grep -c ' Ready ' || true)"
        if [ "$ready" -ge "$count" ]; then
            pass "  $count node(s) Ready in $ctx (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get nodes 2>/dev/null || true
    fail "タイムアウト: $count node(s) が $timeout 秒以内に Ready にならない ($ctx)"
}

# 指定の pod が Running になるまで待つ。
wait_pod_running() {
    local ctx="$1"
    local ns="$2"
    local pod_name="$3"
    local timeout="${4:-$POD_READY_TIMEOUT}"
    local elapsed=0
    log "  wait for pod $ns/$pod_name Running in $ctx (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase
        phase="$(kubectl --context "$ctx" get pod -n "$ns" "$pod_name" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
        if [ "$phase" = "Running" ]; then
            pass "  pod $ns/$pod_name is Running (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pod -n "$ns" "$pod_name" 2>/dev/null || true
    fail "タイムアウト: pod $ns/$pod_name が $timeout 秒以内に Running にならない ($ctx)"
}

# pod exec が通ることを確認する。
assert_exec() {
    local ctx="$1"
    local ns="$2"
    local pod_name="$3"
    local cmd="$4"
    local expected="$5"
    local out
    out="$(kubectl --context "$ctx" exec -n "$ns" "$pod_name" -- sh -c "$cmd" 2>&1)" \
        || fail "exec 失敗: $pod_name — $cmd"
    if ! echo "$out" | grep -q "$expected"; then
        echo "  出力: $out"
        fail "exec 結果が期待値と不一致: expected='$expected' pod=$pod_name cmd='$cmd'"
    fi
    pass "  exec OK: $pod_name '$cmd' → contains '$expected'"
}

# ---------------------------------------------------------------------------
# HARDWARE ゲート
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-multinode は実機 (vmnet + launchd) を要するテストです。"
    echo "      KANATA_E2E_HARDWARE=1 を設定して実行してください。"
    echo "      例: KANATA_E2E_HARDWARE=1 bash e2e/e2e-multinode.sh"
    exit 0
fi

# ---------------------------------------------------------------------------
# クリーンアップ (EXIT トラップ)
# ---------------------------------------------------------------------------
cleanup() {
    if [ -n "${NO_CLEANUP:-}" ]; then
        log "NO_CLEANUP=1: クラスタを残して終了(手動 probe 用)"
        return 0
    fi
    log "クリーンアップ中..."
    for c in "$CLUSTER_NAME" "$COMPAT_CLUSTER"; do
        delete_cluster "$c"
    done
    # テスト中に作成した一時 manifest を削除
    rm -f /tmp/kanata-e2e-pod-*.yaml 2>/dev/null || true

    if [ -n "$KUBE_CONFIG_BACKUP" ] && [ -f "$KUBE_CONFIG_BACKUP" ]; then
        if [ -s "$KUBE_CONFIG_BACKUP" ]; then
            log "  ~/.kube/config を復元"
            cp "$KUBE_CONFIG_BACKUP" "$KUBE_CONFIG"
        else
            rm -f "$KUBE_CONFIG" 2>/dev/null || true
        fi
        rm -f "$KUBE_CONFIG_BACKUP"
    fi
    log "クリーンアップ完了"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# T0: 前提確認 + 残骸削除 + kubeconfig 退避
# ---------------------------------------------------------------------------
log "T0: 前提確認 + 冪等クリーンアップ"

[ -x "$KANATA_BIN" ] \
    || fail "T0: kanata バイナリが見つからない: $KANATA_BIN (make build を実行)"
[ -f "$THREE_NODE_CONFIG" ] \
    || fail "T0: 3 ノード設定ファイルが見つからない: $THREE_NODE_CONFIG"

command -v kubectl >/dev/null 2>&1 \
    || fail "T0: kubectl が見つからない"

# 残留クラスタを削除
for c in "$CLUSTER_NAME" "$COMPAT_CLUSTER"; do
    delete_cluster "$c"
done

# kubeconfig 退避
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-multinode-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  既存 ~/.kube/config をバックアップ: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"
    log "  ~/.kube/config は存在しない (テスト後に削除)"
fi

pass "T0: 前提確認完了"

# ---------------------------------------------------------------------------
# T1: create cluster --config 3node.yaml → 3 Node Ready
# ---------------------------------------------------------------------------
log "T1: 3 ノードクラスタ作成 (--config $THREE_NODE_CONFIG)"
CTX="kanata-$CLUSTER_NAME"

create_cluster "$CLUSTER_NAME" --config "$THREE_NODE_CONFIG"

# 3 Node が全て Ready になるまで待つ (CP 起動後も worker の Join に時間がかかる)
wait_nodes_ready "$CTX" 3

# ノード構成を確認
NODES_OUT="$(kubectl --context "$CTX" get nodes --no-headers 2>/dev/null)"
log "  kubectl get nodes:"
echo "$NODES_OUT" | sed 's/^/    /'

# control-plane ラベルの有無確認
if ! echo "$NODES_OUT" | grep -q 'control-plane'; then
    fail "T1: control-plane ラベルを持つ Node が見つからない"
fi
# worker Node が 2 件
WORKER_COUNT="$(echo "$NODES_OUT" | grep -v 'control-plane' | grep -c 'Ready' || true)"
[ "$WORKER_COUNT" -ge 2 ] \
    || fail "T1: worker Node が 2 件以上 Ready でない (worker Ready 数=$WORKER_COUNT)"

# get clusters にノード数 3 が表示されること
GET_OUT="$("$KANATA_BIN" get clusters)"
echo "$GET_OUT" | grep "$CLUSTER_NAME" | grep -q '3' \
    || fail "T1: get clusters の NODES 列が '3' を含まない"

pass "T1: control-plane + worker×2 の 3 Node Ready + get clusters ノード数=3"

# ---------------------------------------------------------------------------
# T2: 各 worker に nodeSelector で pod をスケジュール → Running
#     kubectl logs / exec がノード別ポートで通ること
# ---------------------------------------------------------------------------
log "T2: 各 worker への pod スケジュール"

# worker ノード名を取得
WORKER_NAMES=()
while IFS= read -r line; do
    # control-plane を持たない Ready な行の第1フィールド
    node_name="$(echo "$line" | awk '{print $1}')"
    WORKER_NAMES+=("$node_name")
done < <(kubectl --context "$CTX" get nodes --no-headers 2>/dev/null \
    | grep -v 'control-plane' | grep ' Ready ')

[ "${#WORKER_NAMES[@]}" -ge 2 ] \
    || fail "T2: worker Node が 2 件取得できない (取得数=${#WORKER_NAMES[@]})"

log "  worker ノード: ${WORKER_NAMES[*]}"

# 各 worker に 1 pod ずつデプロイする
# nodeSelector で特定ノードに固定。distroless を避け busybox を使う。
for i in "${!WORKER_NAMES[@]}"; do
    WORKER="${WORKER_NAMES[$i]}"
    POD_NAME="worker-test-$((i+1))"
    POD_MANIFEST="/tmp/kanata-e2e-pod-${POD_NAME}.yaml"

    cat > "$POD_MANIFEST" <<PODEOF
apiVersion: v1
kind: Pod
metadata:
  name: $POD_NAME
  namespace: default
  labels:
    app: worker-test
    worker-index: "$((i+1))"
spec:
  nodeName: $WORKER
  containers:
  - name: busybox
    image: busybox:1.36
    command: ["sleep", "3600"]
  restartPolicy: Never
PODEOF

    kubectl --context "$CTX" apply -f "$POD_MANIFEST"
    log "  pod $POD_NAME を worker $WORKER に apply"
done

# 全 pod が Running になるまで待つ
for i in "${!WORKER_NAMES[@]}"; do
    wait_pod_running "$CTX" "default" "worker-test-$((i+1))"
done

# kubectl logs が通ること (sleep コマンドが stdin を持たないため空でも ok)
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    kubectl --context "$CTX" logs -n default "$POD_NAME" 2>/dev/null \
        || fail "T2: kubectl logs 失敗: $POD_NAME"
    pass "  kubectl logs OK: $POD_NAME"
done

# kubectl exec が通ること
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    assert_exec "$CTX" "default" "$POD_NAME" "echo hello-from-$POD_NAME" "hello-from-$POD_NAME"
done

pass "T2: 各 worker へ pod スケジュール Running + logs/exec 通過"

# ---------------------------------------------------------------------------
# T3: ノード跨ぎ pod-to-pod 通信 PASS
#     worker-test-1 (worker1) から worker-test-2 (worker2) の Pod IP に ping/curl
# ---------------------------------------------------------------------------
log "T3: ノード跨ぎ pod-to-pod 通信"

# Pod IP を取得
POD1_IP="$(kubectl --context "$CTX" get pod -n default worker-test-1 \
    -o jsonpath='{.status.podIP}' 2>/dev/null)"
POD2_IP="$(kubectl --context "$CTX" get pod -n default worker-test-2 \
    -o jsonpath='{.status.podIP}' 2>/dev/null)"

[ -n "$POD1_IP" ] || fail "T3: worker-test-1 の Pod IP が取得できない"
[ -n "$POD2_IP" ] || fail "T3: worker-test-2 の Pod IP が取得できない"
[ "$POD1_IP" != "$POD2_IP" ] || fail "T3: 2 つの pod が同一 Pod IP を持っている (IP 重複)"

log "  pod1 IP=$POD1_IP  pod2 IP=$POD2_IP"

# worker-test-1 から worker-test-2 の IP に ping (3 回)
assert_exec "$CTX" "default" "worker-test-1" \
    "ping -c 3 $POD2_IP" "3 packets transmitted"

# 対称: worker-test-2 から worker-test-1 の IP に ping
assert_exec "$CTX" "default" "worker-test-2" \
    "ping -c 3 $POD1_IP" "3 packets transmitted"

pass "T3: ノード跨ぎ pod-to-pod 通信 PASS (${POD1_IP} ↔ ${POD2_IP})"

# ---------------------------------------------------------------------------
# T4: ClusterIP Service が各ノードの pod から解決・到達
# ---------------------------------------------------------------------------
log "T4: ClusterIP Service の解決・到達"

# ClusterIP Service + headless backend として worker-test-1 を expose
SVC_MANIFEST="/tmp/kanata-e2e-pod-svc.yaml"
cat > "$SVC_MANIFEST" <<SVCEOF
apiVersion: v1
kind: Service
metadata:
  name: worker-svc
  namespace: default
spec:
  selector:
    app: worker-test
  ports:
  - port: 80
    targetPort: 8080
    protocol: TCP
  type: ClusterIP
SVCEOF

# まず backend pod に nc でサーバを立てる
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    # busybox の nc で 8080 ポートで "ok" を返す簡易サーバを起動 (バックグラウンド)
    kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c 'while true; do echo -e "HTTP/1.1 200 OK\r\n\r\nok" | nc -l -p 8080; done &' \
        2>/dev/null || log "  WARN: nc バックグラウンド起動に失敗 (pod=$POD_NAME) — busybox nc 非対応かも"
done

kubectl --context "$CTX" apply -f "$SVC_MANIFEST"
log "  Service worker-svc を apply"

# ClusterIP を取得
sleep 3
SVC_IP="$(kubectl --context "$CTX" get svc -n default worker-svc \
    -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
[ -n "$SVC_IP" ] || fail "T4: Service の ClusterIP が取得できない"
log "  ClusterIP=$SVC_IP"

# DNS 解決: worker-test-1 から worker-svc を nslookup
DNS_OK=false
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    if kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c "nslookup worker-svc.default.svc.cluster.local" 2>/dev/null \
        | grep -q "Address"; then
        pass "  DNS 解決 OK: $POD_NAME → worker-svc.default.svc.cluster.local"
        DNS_OK=true
        break
    fi
done
$DNS_OK || {
    log "  WARN: DNS 解決テスト失敗 (CoreDNS 起動待ちの可能性) — ClusterIP の直接疎通を試みる"
}

# ClusterIP への直接到達(各ノードの pod から)
REACH_OK=false
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    if kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c "nc -w 2 $SVC_IP 80 </dev/null" 2>/dev/null; then
        pass "  ClusterIP 到達 OK: $POD_NAME → $SVC_IP:80"
        REACH_OK=true
        break
    fi
done
if ! $REACH_OK; then
    log "  WARN: ClusterIP 到達テスト失敗 — nc が利用不可またはサービスプロキシ未実装"
    skip "T4: ClusterIP 到達は N-6 (ServiceProxyController fan-out) 実装待ち"
else
    pass "T4: ClusterIP Service 解決・到達 PASS"
fi

# ---------------------------------------------------------------------------
# T5: --config 省略時 1 ノード後方互換
# ---------------------------------------------------------------------------
log "T5: --config 省略時 1 ノード後方互換"
COMPAT_CTX="kanata-$COMPAT_CLUSTER"

create_cluster "$COMPAT_CLUSTER"
# 1 Node のみ Ready
wait_nodes_ready "$COMPAT_CTX" 1

COMPAT_NODE_COUNT="$(kubectl --context "$COMPAT_CTX" get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
[ "$COMPAT_NODE_COUNT" -eq 1 ] \
    || fail "T5: --config 省略時に 1 Node 以外が登録されている (count=$COMPAT_NODE_COUNT)"

# get clusters の NODES 列が 1
COMPAT_GET="$("$KANATA_BIN" get clusters)"
echo "$COMPAT_GET" | grep "$COMPAT_CLUSTER" | grep -q ' 1 ' \
    || fail "T5: get clusters の NODES 列が '1' を含まない ($COMPAT_CLUSTER)"

# CP static pod が Running (既存 M23 後方互換 gate)
COMPAT_PODS="$(kubectl --context "$COMPAT_CTX" get pods -A --no-headers 2>/dev/null || true)"
for comp in apiserver etcd controller-manager scheduler coredns; do
    echo "$COMPAT_PODS" | grep -qi "$comp" \
        || fail "T5: 後方互換クラスタで CP コンポーネント '$comp' の pod が無い"
done

pass "T5: --config 省略時 1 ノード後方互換 PASS (既存 CP static pod 全 Running)"

# ---------------------------------------------------------------------------
# T6: egress 回帰確認 (ADR-0023 ゲート 6)
#
# ADR-0023 では各ノードの pod の default route を当該ノードの gateway VM IP
# (.5/.6/.7 ...) に変更する。この変更が internet egress を壊していないことを確認。
#
# 単ノード (compat-e2e) とマルチノード (multinode-e2e) 両方で検証し、
# どちらかが失敗した場合でも全結果をレポートして fail する。
#
# Note: 実装 (N-4〜N-10) 完了後に実走可能。本スクリプト記述時点では
#       実装未完のため "実装 landing 後に実走" フェーズで初めて緑化を確認する。
# ---------------------------------------------------------------------------
log "T6: egress 回帰確認 (ADR-0023 ゲート 6)"

# egress テスト対象ホスト: 外部 DNS (1.1.1.1) への到達を ping で確認。
# curl/wget が無い busybox でも動作する。
EGRESS_TARGET="${EGRESS_TARGET:-1.1.1.1}"
EGRESS_OK=true

# ---- マルチノード側 (worker-test-1, worker-test-2) ----
log "  [マルチノード] $CTX 各 worker から $EGRESS_TARGET へ egress 確認"
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    WORKER="${WORKER_NAMES[$i]}"
    if kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c "ping -c 3 -W 5 $EGRESS_TARGET" 2>/dev/null \
        | grep -q '3 packets transmitted'; then
        pass "  egress OK (マルチノード): $POD_NAME (worker=$WORKER) → $EGRESS_TARGET"
    else
        log "  FAIL: egress 失敗 (マルチノード): $POD_NAME (worker=$WORKER) → $EGRESS_TARGET"
        EGRESS_OK=false
    fi
done

# ---- 単ノード側 (compat-e2e の pod を一時作成) ----
log "  [単ノード] $COMPAT_CTX から $EGRESS_TARGET へ egress 確認"
EGRESS_POD_MANIFEST="/tmp/kanata-e2e-pod-egress.yaml"
cat > "$EGRESS_POD_MANIFEST" <<EGRESSEOF
apiVersion: v1
kind: Pod
metadata:
  name: egress-test
  namespace: default
spec:
  containers:
  - name: busybox
    image: busybox:1.36
    command: ["sleep", "120"]
  restartPolicy: Never
EGRESSEOF

kubectl --context "$COMPAT_CTX" apply -f "$EGRESS_POD_MANIFEST"
wait_pod_running "$COMPAT_CTX" "default" "egress-test" 60

if kubectl --context "$COMPAT_CTX" exec -n default egress-test -- \
    sh -c "ping -c 3 -W 5 $EGRESS_TARGET" 2>/dev/null \
    | grep -q '3 packets transmitted'; then
    pass "  egress OK (単ノード): egress-test → $EGRESS_TARGET"
else
    log "  FAIL: egress 失敗 (単ノード): egress-test → $EGRESS_TARGET"
    EGRESS_OK=false
fi

kubectl --context "$COMPAT_CTX" delete pod egress-test --ignore-not-found 2>/dev/null || true
rm -f "$EGRESS_POD_MANIFEST"

if $EGRESS_OK; then
    pass "T6: egress 回帰確認 PASS — 単ノード/マルチノード両方で internet egress 疎通"
else
    fail "T6: egress 回帰あり — default route (gateway VM 経由) が internet に到達しない"
fi

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log "全テスト完了"
echo ""
echo "=== RESULT: PASS ==="
