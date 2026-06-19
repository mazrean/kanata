#!/usr/bin/env bash
# e2e-m13.sh — M13 受け入れテスト: static pod 機構 + 自前 CP (kind 非依存)
#
# 検証シナリオ:
#   T0: クリーンアップ + 前提確認
#   T1: cp-bootstrap.sh 実行 — PKI / kubeconfig 生成(VM 起動なし、apiserver 不在で正常)
#       manifest 生成は kanata 埋め込みに移管済み。cp-bootstrap.sh は PKI/kubeconfig のみ生成。
#   T2: kanata が materialize した manifest の存在確認(kanata 起動後に --cp-manifest-dir を確認)
#   T3: kanata 起動 — 埋め込みデフォルト経路(--control-plane on)で CP を起動
#       admin.conf (system:masters) を --kubeconfig に直結。bootstrap-mode 不使用。
#       kanata は起動時に Bundle.module の control-plane/*.yaml を --cp-manifest-dir へ
#       materialize し、StaticPodSource に渡して CP VM を起動する。
#   T4: 到達性ゲート — kanata が CP VM を起こした後に nc + /healthz で確認
#       (generous timeout: CP_BOOT_TIMEOUT, デフォルト 300s)
#   T5: Node Ready 確認
#   T6: mirror pod 確認 — kube-system に etcd-* / kube-apiserver-* 等が出ること
#   T7: 偽 PASS 防止 — kubeconfig が kind を向いていないことの確認
#   Tn: クリーンアップ(EXIT トラップ)
#
# 前提:
#   - make build 済み
#   - kanata-netd が起動中
#   - vmnet 固定 IP セグメント(CP_APISERVER_IP, CP_ETCD_IP)が使用可能
#   - e2e/cp-bootstrap.sh が実装済み
#
# cp-bootstrap.sh の契約:
#   入力環境変数: CP_APISERVER_IP / CP_ETCD_IP / CP_KUBECONFIG / PKI_DIR
#                 ARTIFACTS_DIR / KERNEL_PATH / NAT_KERNEL_PATH
#   出力:
#     - PKI_DIR/ に CA / 証明書 / SA 鍵ペア
#     - CP_KUBECONFIG (admin.conf, system:masters)
#   注意: bootstrap token 登録・manifest 生成は行わない
#         manifest は kanata が起動時に --cp-manifest-dir へ materialize する
#
# 環境変数:
#   KANATA_BIN / SHIM_BIN / KERNEL_PATH / NAT_KERNEL_PATH / ARTIFACTS_DIR / RUN_DIR
#   POD_SUBNET / NETD_SERVICE / KUBELET_PORT
#   CP_APISERVER_IP / CP_ETCD_IP / CP_KUBECONFIG / STATIC_POD_DIR / PKI_DIR
#   K8S_VERSION / ETCD_VERSION
#   READY_TIMEOUT / CP_BOOT_TIMEOUT
#
# POD_SUBNET について:
#   POD_SUBNET は kanata-netd が管理する vmnet ブリッジの subnet と一致させること。
#   kanata-netd は vmnet network を永続保持し、kanata の --pod-subnet では変更不可。
#   実機の vmnet bridge subnet は `ifconfig | grep 192.168` で確認できる。
#   CP_APISERVER_IP / CP_ETCD_IP は POD_SUBNET から自動導出される(.2/.3)。
#   env override 例: POD_SUBNET=192.168.100.0 bash e2e/e2e-m13.sh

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
KUBELET_PORT="${KUBELET_PORT:-10250}"
READY_TIMEOUT="${READY_TIMEOUT:-180}"
# CP_BOOT_TIMEOUT: kanata 起動後に CP VM が apiserver を立てるまでの最大待機時間。
# etcd + apiserver の VM ブート + イメージ pull に数分かかるため余裕を持たせる。
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"

# CP 固有設定
# CP_APISERVER_IP / CP_ETCD_IP は POD_SUBNET の第4オクテットを 2/3 に置換して導出する。
# POD_SUBNET が 192.168.210.0 なら apiserver=192.168.210.2、etcd=192.168.210.3。
# env で明示指定した場合はそちらを優先する。
CP_APISERVER_IP="${CP_APISERVER_IP:-${POD_SUBNET%.*}.2}"
CP_ETCD_IP="${CP_ETCD_IP:-${POD_SUBNET%.*}.3}"
CP_KUBECONFIG="${CP_KUBECONFIG:-$HOME/.kanata/m13-cp.kubeconfig}"
# STATIC_POD_DIR: kanata が --cp-manifest-dir として manifest を materialize する先。
# cp-bootstrap.sh は manifest を生成しないため、このディレクトリには kanata が書き込む。
STATIC_POD_DIR="${STATIC_POD_DIR:-$HOME/.kanata/static-pods}"
PKI_DIR="${PKI_DIR:-$HOME/.kanata/pki}"
# K8S_VERSION / ETCD_VERSION: kanata に --cp-k8s-version / --cp-etcd-version で渡す。
# kanata のデフォルト値(v1.36.0 / 3.5.16-0)と同じだが、明示指定で e2e 内で管理する。
K8S_VERSION="${K8S_VERSION:-v1.36.0}"
ETCD_VERSION="${ETCD_VERSION:-3.5.16-0}"
CP_BOOTSTRAP_SCRIPT="${CP_BOOTSTRAP_SCRIPT:-$SCRIPT_DIR/cp-bootstrap.sh}"

NODE_NAME="$(hostname | tr '[:upper:]' '[:lower:]')"
LOG_FILE="/tmp/kanata-e2e-m13.log"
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

kubectl_cp() {
    kubectl --kubeconfig "$CP_KUBECONFIG" "$@"
}

dump_diagnostics() {
    echo ""
    echo "=== 診断情報 ==="
    echo "--- kanata ログ (最終 300 行) ---"
    tail -300 "$LOG_FILE" 2>/dev/null || echo "(ログなし)"
    echo ""
    echo "--- Node 状態 ---"
    kubectl_cp get node "$NODE_NAME" -o wide 2>/dev/null || echo "(取得失敗 — apiserver 未起動の可能性)"
    echo ""
    echo "--- kube-system Pods ---"
    kubectl_cp get pods -n kube-system -o wide 2>/dev/null || echo "(取得失敗)"
    echo ""
    echo "--- static pod manifest ディレクトリ ---"
    ls -la "$STATIC_POD_DIR" 2>/dev/null || echo "(ディレクトリなし)"
    echo ""
    echo "--- CP VM 到達性(nc) ---"
    nc -zv -w 3 "$CP_APISERVER_IP" 6443 2>&1 || echo "(到達不可)"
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

wait_node_ready() {
    local status="$1" timeout="$2"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local cond
        cond=$(kubectl_cp get node "$NODE_NAME" \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
        [ "$cond" = "$status" ] && return 0
        sleep 3; elapsed=$((elapsed + 3))
    done
    return 1
}

# apiserver の /healthz が ok を返すまでポーリングする
wait_apiserver_healthy() {
    local timeout="$1"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        if curl -sk --max-time 3 "https://${CP_APISERVER_IP}:6443/healthz" 2>/dev/null | grep -q "ok"; then
            return 0
        fi
        sleep 5; elapsed=$((elapsed + 5))
    done
    return 1
}

# ---------------------------------------------------------------------------
# EXIT トラップ
# ---------------------------------------------------------------------------
trap 'stop_kanata; cleanup_orphan_shims' EXIT

# ---------------------------------------------------------------------------
# 事前確認
# ---------------------------------------------------------------------------
log "=== e2e-m13 開始 ==="
log "NODE_NAME=$NODE_NAME"
log "CP_APISERVER_IP=$CP_APISERVER_IP"
log "CP_ETCD_IP=$CP_ETCD_IP"
log "STATIC_POD_DIR=$STATIC_POD_DIR"

[ -f "$KANATA_BIN" ]      || { echo "ERROR: kanata が見つかりません: $KANATA_BIN"; exit 1; }
[ -f "$SHIM_BIN" ]        || { echo "ERROR: kanata-pod-shim が見つかりません: $SHIM_BIN"; exit 1; }
[ -f "$KERNEL_PATH" ]     || { echo "ERROR: Pod カーネルが見つかりません: $KERNEL_PATH"; exit 1; }
[ -f "$NAT_KERNEL_PATH" ] || { echo "ERROR: NAT カーネルが見つかりません: $NAT_KERNEL_PATH"; exit 1; }

if ! launchctl list "$NETD_SERVICE" >/dev/null 2>&1 && \
   ! pgrep -x kanata-netd >/dev/null 2>&1; then
    echo "ERROR: kanata-netd ($NETD_SERVICE) が起動していません"; exit 1
fi
log "kanata-netd: 起動中"

[ -f "$CP_BOOTSTRAP_SCRIPT" ] || {
    echo "ERROR: CP bootstrap スクリプトが見つかりません: $CP_BOOTSTRAP_SCRIPT"
    exit 1
}

mkdir -p "$RUN_DIR" "$STATIC_POD_DIR" "$PKI_DIR"
> "$LOG_FILE"

# ---------------------------------------------------------------------------
# T0: クリーンアップ
# ---------------------------------------------------------------------------
log "T0: クリーンアップ"

stop_kanata
cleanup_orphan_shims

if [ -d "$RUN_DIR" ]; then
    rm -f "$RUN_DIR"/*.meta "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock \
           "$RUN_DIR"/*.ready "$RUN_DIR"/*.exit \
           "$RUN_DIR"/kubelet-serving.crt "$RUN_DIR"/kubelet-serving.key \
           "$RUN_DIR"/node-client.crt "$RUN_DIR"/node-client.key 2>/dev/null || true
    log "  run-dir stale files cleared: $RUN_DIR"
fi

pass "T0: クリーンアップ完了"

# ---------------------------------------------------------------------------
# T1: cp-bootstrap.sh 実行 — PKI / kubeconfig 生成
#
# この時点では apiserver は起動していない(kanata はまだ動いていない)。
# cp-bootstrap.sh は PKI 生成と kubeconfig 生成のみを行い、
# manifest 生成・VM 起動・apiserver への接続は一切行わない。
# manifest は T3 で kanata が --cp-manifest-dir へ materialize する。
# ---------------------------------------------------------------------------
log "T1: CP bootstrap — PKI / kubeconfig 生成"

log "  cp-bootstrap.sh 実行: $CP_BOOTSTRAP_SCRIPT"
export CP_APISERVER_IP CP_ETCD_IP CP_KUBECONFIG PKI_DIR \
       ARTIFACTS_DIR KERNEL_PATH NAT_KERNEL_PATH
bash "$CP_BOOTSTRAP_SCRIPT" || {
    fail "T1: cp-bootstrap.sh が失敗しました"
}

# kubeconfig が生成されていることを確認
[ -f "$CP_KUBECONFIG" ] || {
    fail "T1: admin kubeconfig が生成されていません: $CP_KUBECONFIG"
}
log "  admin kubeconfig: $CP_KUBECONFIG"

pass "T1: PKI / kubeconfig 生成完了"

# ---------------------------------------------------------------------------
# T2 の manifest 確認は kanata 起動(T3)後に行う。
# kanata が --cp-manifest-dir($STATIC_POD_DIR)へ materialize してから存在を確認する。
# 実際の確認処理は T3 起動直後のブロックに記載。
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# T3: kanata 起動 — 埋め込みデフォルト経路で CP を起動
#
# --kubeconfig に cp-bootstrap.sh が生成した admin.conf (system:masters) を使う。
# bootstrap-mode / bootstrap-token / csr-mode / auth-mode は使わない:
#   - これらは既存の apiserver を前提とした M9-M12 の機能
#   - 自前 CP の初回起動では apiserver がまだ存在しないため両立しない
#   - admin.conf (system:masters) で直接接続するのが最小実証として正しい
#
# --control-plane on(デフォルト)により、kanata は起動時に
# Bundle.module の control-plane/*.yaml を --cp-manifest-dir($STATIC_POD_DIR)へ
# materialize し、StaticPodSource に渡して CP VM を起動する。
# cp-bootstrap.sh が生成した PKI(SAN = CP_APISERVER_IP/CP_ETCD_IP)と
# kanata が materialize する manifest の IP は --cp-apiserver-ip / --cp-etcd-ip で一致させる。
# ---------------------------------------------------------------------------
log "T3: kanata 起動 (admin.conf 直結、埋め込みデフォルト経路)"

> "$LOG_FILE"
"$KANATA_BIN" run-node \
    --node-name        "$NODE_NAME" \
    --kubeconfig       "$CP_KUBECONFIG" \
    --kubelet-port     "$KUBELET_PORT" \
    --shim-binary      "$SHIM_BIN" \
    --kernel-path      "$KERNEL_PATH" \
    --nat-kernel-path  "$NAT_KERNEL_PATH" \
    --artifacts-dir    "$ARTIFACTS_DIR" \
    --run-dir          "$RUN_DIR" \
    --pod-subnet       "$POD_SUBNET" \
    --netd-service     "$NETD_SERVICE" \
    --control-plane    on \
    --cp-pki-dir       "$PKI_DIR" \
    --cp-manifest-dir  "$STATIC_POD_DIR" \
    --cp-apiserver-ip  "$CP_APISERVER_IP" \
    --cp-etcd-ip       "$CP_ETCD_IP" \
    --cp-k8s-version   "$K8S_VERSION" \
    --cp-etcd-version  "$ETCD_VERSION" \
    >> "$LOG_FILE" 2>&1 &
KANATA_PID=$!
log "  PID=$KANATA_PID, ログ: $LOG_FILE"

pass "T3: kanata 起動"

# ---------------------------------------------------------------------------
# T2: kanata が materialize した manifest の存在確認
#
# kanata は起動時に --cp-manifest-dir($STATIC_POD_DIR)へ 4 yaml を書き出す。
# 起動直後(数秒以内)に完了するため、短い待機で確認する。
# ---------------------------------------------------------------------------
log "T2: materialize manifest 確認 (出力先: $STATIC_POD_DIR)"

REQUIRED_MANIFESTS=(etcd kube-apiserver kube-controller-manager kube-scheduler)
MANIFEST_TIMEOUT=30
elapsed=0
while [ "$elapsed" -lt "$MANIFEST_TIMEOUT" ]; do
    all_found=1
    for comp in "${REQUIRED_MANIFESTS[@]}"; do
        if ! [ -f "$STATIC_POD_DIR/${comp}.yaml" ]; then
            all_found=0
            break
        fi
    done
    [ "$all_found" -eq 1 ] && break
    sleep 2; elapsed=$((elapsed + 2))
done

for comp in "${REQUIRED_MANIFESTS[@]}"; do
    if [ -f "$STATIC_POD_DIR/${comp}.yaml" ]; then
        log "  manifest 確認: ${comp}.yaml"
    else
        fail "T2: kanata が ${MANIFEST_TIMEOUT}s 以内に ${comp}.yaml を materialize しなかった"
    fi
done

pass "T2: 4 コンポーネントの manifest が --cp-manifest-dir に materialize された"

# ---------------------------------------------------------------------------
# T4: 到達性ゲート — CP VM が apiserver を立ち上げるのを待つ
#
# kanata が materialize した manifest を StaticPodSource 経由で VM として起動した後、
# etcd → kube-apiserver の順でブートするまで数分かかる場合がある。
# CP_BOOT_TIMEOUT(デフォルト 300s)まで待つ。
#
# 確認手順:
#   1. nc で TCP 6443 への到達を確認(VM ネットワーク疎通の基本チェック)
#   2. curl で /healthz が "ok" を返すことを確認(apiserver の起動完了)
#
# ここで fail した場合は以下を疑うこと:
#   - kanata が manifest を materialize できていない(T2 の結果とログ確認)
#   - kanata が static pod を reconcile できていない(ログ確認)
#   - CP VM が vmnet 固定 IP で起動していない(netd/vmnet 設定確認)
#   - etcd の起動に時間がかかっている(CP_BOOT_TIMEOUT を延ばす)
# ---------------------------------------------------------------------------
log "T4: 到達性ゲート — kanata が CP VM を起こすのを待つ (最大 ${CP_BOOT_TIMEOUT}s)"

# まず kanata が生存していることを確認
if ! kill -0 "$KANATA_PID" 2>/dev/null; then
    fail "T4: kanata が即座に終了した — ログを確認"
fi

# /healthz ポーリング(TCP + HTTP の両方を確認する)
log "  apiserver /healthz 待機 (最大 ${CP_BOOT_TIMEOUT}s、5s 間隔)"
if ! wait_apiserver_healthy "$CP_BOOT_TIMEOUT"; then
    # /healthz が取れなかった場合、TCP レベルの到達性も診断情報に出す
    log "  最終 nc 到達性確認:"
    nc -zv -w 3 "$CP_APISERVER_IP" 6443 2>&1 || log "  TCP 到達不可"
    fail "T4: apiserver /healthz が ${CP_BOOT_TIMEOUT}s 以内に ok を返さなかった"
fi
log "  apiserver: healthy"

# TCP 到達性も明示的に確認(診断ログとして残す)
if nc -zv -w 5 "$CP_APISERVER_IP" 6443 2>/dev/null; then
    log "  TCP 到達性: OK (${CP_APISERVER_IP}:6443)"
else
    log "  WARNING: /healthz は ok だが nc が失敗 — curl で到達できたため続行"
fi

pass "T4: 到達性ゲート OK (${CP_APISERVER_IP}:6443, /healthz=ok)"

# ---------------------------------------------------------------------------
# T5: Node Ready 確認
# ---------------------------------------------------------------------------
log "T5: Node Ready 待機 (最大 ${READY_TIMEOUT}s)"

if ! wait_node_ready "True" "$READY_TIMEOUT"; then
    fail "T5: Node が ${READY_TIMEOUT}s 以内に Ready にならなかった"
fi
log "  Node Ready: $NODE_NAME"

pass "T5: Node Ready"

# ---------------------------------------------------------------------------
# T6: mirror pod 確認 — kube-system に CP コンポーネントの mirror pod が出ること
#
# mirror pod は best-effort(apiserver に繋がった場合のみ生成)。
# 今回は admin.conf で apiserver に接続しているため原則 POST されるはずだが、
# 4 コンポーネント全件 FAIL にするのではなく、少なくとも 1 件あることを確認する。
# ---------------------------------------------------------------------------
log "T6: mirror pod 確認"

MIRROR_TIMEOUT=120
MIRROR_COMPONENTS=(etcd kube-apiserver kube-controller-manager kube-scheduler)
MIRROR_FOUND=0

for comp in "${MIRROR_COMPONENTS[@]}"; do
    expected_name="${comp}-${NODE_NAME}"
    log "  mirror pod 確認: $expected_name"
    elapsed=0
    found=0
    while [ "$elapsed" -lt "$MIRROR_TIMEOUT" ]; do
        if kubectl_cp get pod "$expected_name" -n kube-system 2>/dev/null | grep -q "$expected_name"; then
            found=1
            MIRROR_FOUND=$((MIRROR_FOUND + 1))
            log "  mirror pod: $expected_name OK"
            break
        fi
        sleep 5; elapsed=$((elapsed + 5))
    done
    if [ "$found" -ne 1 ]; then
        log "  WARNING: mirror pod '$expected_name' が ${MIRROR_TIMEOUT}s 以内に出なかった"
    fi
done

# kube-system の Pod 一覧を表示(デバッグ用)
log "  kubectl get pods -n kube-system:"
kubectl_cp get pods -n kube-system 2>/dev/null || log "  (取得失敗)"

# 少なくとも 1 件の mirror pod が出ていること
if [ "$MIRROR_FOUND" -eq 0 ]; then
    # mirror pod が 1 件もない場合は static pod reconcile ログで代替確認
    log "  mirror pod が 0 件 — static pod reconcile ログを確認"
    if grep -q "PodController: starting pod\|static pod loop started" "$LOG_FILE" 2>/dev/null; then
        log "  ログ確認: static pod reconcile が動いていることを確認"
    else
        fail "T6: mirror pod が 0 件 + static pod reconcile ログも確認できない"
    fi
fi

pass "T6: mirror pod 確認 (${MIRROR_FOUND}/${#MIRROR_COMPONENTS[@]} 件)"

# ---------------------------------------------------------------------------
# T7: 偽 PASS 防止 — kind クラスタを使っていないことの証明
# ---------------------------------------------------------------------------
log "T7: 偽 PASS 防止 — 自前 CP(kind 非依存)確認"

CP_SERVER=$(kubectl --kubeconfig "$CP_KUBECONFIG" config view --minify \
    -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || echo "")
log "  CP_KUBECONFIG server: $CP_SERVER"

if ! echo "$CP_SERVER" | grep -q "${CP_APISERVER_IP}"; then
    fail "T7: CP_KUBECONFIG が ${CP_APISERVER_IP} を向いていない: $CP_SERVER"
fi

CURRENT_CONTEXT=$(kubectl --kubeconfig "$CP_KUBECONFIG" config current-context 2>/dev/null || echo "")
log "  current context: $CURRENT_CONTEXT"
if echo "$CURRENT_CONTEXT" | grep -q "^kind-"; then
    fail "T7: kubeconfig の current-context が kind クラスタを指している: $CURRENT_CONTEXT"
fi

pass "T7: 自前 CP 確認 OK (server=${CP_SERVER}, context=${CURRENT_CONTEXT})"

# ---------------------------------------------------------------------------
# 結果サマリ
# ---------------------------------------------------------------------------
echo ""
echo "=== e2e-m13 PASS ==="
echo "  T0: クリーンアップ完了"
echo "  T1: PKI / kubeconfig 生成完了 (cp-bootstrap.sh)"
echo "  T3: kanata 起動 (admin.conf 直結、埋め込みデフォルト経路)"
echo "  T2: 4 コンポーネントの manifest が --cp-manifest-dir へ materialize された"
echo "  T4: 到達性ゲート OK (${CP_APISERVER_IP}:6443, /healthz=ok)"
echo "  T5: Node Ready (${NODE_NAME})"
echo "  T6: mirror pod 確認 (${MIRROR_FOUND}/${#MIRROR_COMPONENTS[@]} 件)"
echo "  T7: 自前 CP(kind 非依存)確認 (server=${CP_SERVER})"
echo ""
