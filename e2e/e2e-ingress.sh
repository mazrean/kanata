#!/usr/bin/env bash
# e2e-ingress.sh — Ingress 受け入れテスト (Traefik + whoami)
#
# 検証ゲート:
#   T0: 前提確認 + 残骸削除 + kubeconfig 退避 + クラスタ作成 (extraPortMappings 付き)
#   T1: Traefik apply → Pod Ready 待ち
#   T2: whoami / Ingress apply → Pod Ready 待ち
#   T3: LoadBalancer EXTERNAL-IP が付与されるか確認 (ハード fail)
#   T4: EXTERNAL-IP 直叩き + Host ヘッダでホスト/パスルーティング検証 (ソフト fail)
#         host→VIP 経路が未検証リスクを持つため警告止まり。
#         T4 が落ちても T5(exec relay)が通れば B2 経路は健全。
#   T5: localhost:PROXY_PORT 経由ルーティング確認 (kanata HostPortProxy = ハード fail)
#         extraPortMappings hostPort:8080 → containerPort:30080 → Traefik → whoami
#   Tn: クリーンアップ (EXIT トラップ)
#
# 前提:
#   - make build 済み (または KANATA_BIN でバイナリ指定)。
#   - kanata バイナリは entitlement 署名済み: vm.entitlements
#     codesign --force --sign - --entitlements signing/vm.entitlements \
#         .build/<arch>-apple-macosx/debug/kanata
#   - B1: LoadBalancer type Service に EXTERNAL-IP を付与する実装が landing 済みであること。
#   - B2: host port-forward (localhost:8080 → Traefik nodePort:30080) 実装が landing 済みであること。
#   - create cluster は root 不可・sudo 不要。本スクリプトも sudo 無しで実行。
#
# T4/T5 fail 設計:
#   T4 (EXTERNAL-IP 直叩き):
#     - ソフト fail — WARN 出力 + T4_FAIL フラグ。E2E_EXIT には影響しない。
#     - 理由: host → VIP (podSubnet .200-.250) の直接到達は macOS の routing 設定依存で
#             「実装は正しいが host 側 route 未設定」で落ちる可能性がある。
#             このリスクを分離するため T4 は警告に留める。
#   T5 (kanata HostPortProxy):
#     - ハード fail — E2E_EXIT=1 を立て最終 RESULT: FAIL に反映。
#     - 理由: extraPortMappings → exec relay 経路は kanata 固有の B2 実装そのものであり
#             ここが落ちると B2 が機能していないことを意味する。
#
# 環境変数:
#   KANATA_BIN            kanata バイナリ (デフォルト: .build/<arch>/debug/kanata)
#   CLUSTER_NAME          テスト用クラスタ名 (デフォルト: ingress-e2e)
#   KUBE_CONFIG           マージ先 kubeconfig (デフォルト: ~/.kube/config)
#   CP_BOOT_TIMEOUT       create cluster の --timeout 秒数 (デフォルト: 300)
#   POD_READY_TIMEOUT     Pod が Running になるまで待つ秒数 (デフォルト: 120)
#   LB_WAIT_TIMEOUT       EXTERNAL-IP が付くまで待つ秒数 (デフォルト: 120)
#   PROXY_PORT            B2 port-forward の localhost ポート (デフォルト: 8080)
#   KANATA_E2E_HARDWARE   1 なら実行。未設定/0 ならスキップして exit 0
#
# 実行例:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/kanata && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-ingress.sh
#
# Makefile ターゲット (配線後に追加):
#   make e2e-ingress   — build 前提 + KANATA_E2E_HARDWARE=1 で実行

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-ingress-e2e}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
POD_READY_TIMEOUT="${POD_READY_TIMEOUT:-120}"
LB_WAIT_TIMEOUT="${LB_WAIT_TIMEOUT:-120}"
PROXY_PORT="${PROXY_PORT:-8080}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
MANIFESTS_DIR="$SCRIPT_DIR/manifests"
TRAEFIK_MANIFEST="$MANIFESTS_DIR/traefik.yaml"
WHOAMI_MANIFEST="$MANIFESTS_DIR/whoami.yaml"
INGRESS_MANIFEST="$MANIFESTS_DIR/ingress.yaml"
# extraPortMappings (containerPort=30080 / hostPort=8080) を持つ 1 ノード構成。
# traefik.yaml の nodePort: 30080 と必ず一致させること。
INGRESS_CLUSTER_CONFIG="$MANIFESTS_DIR/ingress-cluster.yaml"

KUBE_CONFIG_BACKUP=""

# T4/T5 独立フラグ (T4 はソフト fail — E2E_EXIT に影響しない)
T4_FAIL=0
E2E_EXIT=0

# ---------------------------------------------------------------------------
# ユーティリティ
# ---------------------------------------------------------------------------
# 色定数 (e2e-multinode.sh の作法に合わせる)
_GREEN='\033[0;32m'
_RED='\033[0;31m'
_YELLOW='\033[0;33m'
_NC='\033[0m'

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
pass() { echo -e "  ${_GREEN}PASS${_NC}: $*"; }
warn() { echo -e "  ${_YELLOW}WARN${_NC}: $*"; }
fail() {
    echo -e "  ${_RED}FAIL${_NC}: $*"
    E2E_EXIT=1
    dump_diagnostics
}
# T4 専用のソフト fail (E2E_EXIT を立てない)
soft_fail() {
    echo -e "  ${_YELLOW}WARN(T4-soft)${_NC}: $*"
    T4_FAIL=1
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
    echo "--- get clusters ---"
    "$KANATA_BIN" get clusters 2>/dev/null || true
    echo "--- kubectl get nodes ---"
    kubectl --context "$CTX" get nodes 2>/dev/null || echo "(到達不可)"
    echo "--- kubectl get pods -A ---"
    kubectl --context "$CTX" get pods -A 2>/dev/null || echo "(到達不可)"
    echo "--- kubectl get svc -A ---"
    kubectl --context "$CTX" get svc -A 2>/dev/null || echo "(到達不可)"
    echo "--- kubectl get ingress -A ---"
    kubectl --context "$CTX" get ingress -A 2>/dev/null || echo "(到達不可)"
    echo "--- Traefik Pod ログ ---"
    TRAEFIK_POD="$(kubectl --context "$CTX" get pod -n kube-system \
        -l app.kubernetes.io/name=traefik \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo '')"
    if [ -n "$TRAEFIK_POD" ]; then
        kubectl --context "$CTX" logs -n kube-system "$TRAEFIK_POD" --tail=50 2>/dev/null || true
    fi
    echo "--- ログファイル末尾 50 行 ---"
    # shellcheck disable=SC2207
    local logs=($(cluster_logs "$CLUSTER_NAME" | sort -u))
    for lf in ${logs[@]+"${logs[@]}"}; do
        echo "  >>> $lf"
        tail -50 "$lf" 2>/dev/null || true
    done
    echo ""
}

create_cluster() {
    local name="$1"; shift
    log "  create cluster $name (timeout=${CP_BOOT_TIMEOUT}s) $*"
    "$KANATA_BIN" create cluster "$name" --timeout "$CP_BOOT_TIMEOUT" "$@" \
        || { fail "create cluster $name がタイムアウトまたはエラー"; return 1; }
    [ -f "$CLUSTERS_ROOT/$name/cluster.json" ] \
        || { fail "create 後に cluster.json が無い: $CLUSTERS_ROOT/$name/cluster.json"; return 1; }
}

delete_cluster() {
    local name="$1"
    if [ -d "$CLUSTERS_ROOT/$name" ]; then
        log "  delete cluster $name --force"
        "$KANATA_BIN" delete cluster "$name" --force 2>/dev/null \
            || rm -rf "$CLUSTERS_ROOT/$name"
    fi
}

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
            pass "$count node(s) Ready in $ctx (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get nodes 2>/dev/null || true
    fail "タイムアウト: $count node(s) が $timeout 秒以内に Ready にならない ($ctx)"
    return 1
}

# 指定 label を持つ Deployment の全 Pod が Ready になるまで待つ。
wait_deploy_ready() {
    local ctx="$1"
    local ns="$2"
    local label="$3"
    local timeout="${4:-$POD_READY_TIMEOUT}"
    local elapsed=0
    log "  wait for Deployment pods ($label) Ready in $ns/$ctx (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready total
        # Ready condition が True の Pod 数(STATUS=Running ではなく Pod-level Ready condition を見る)
        ready="$(kubectl --context "$ctx" get pods -n "$ns" -l "$label" \
            -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null \
            | grep -c '^True$' || true)"
        total="$(kubectl --context "$ctx" get pods -n "$ns" -l "$label" --no-headers 2>/dev/null \
            | wc -l | tr -d ' ' || echo '0')"
        ready="${ready//[^0-9]/}"; ready="${ready:-0}"
        total="${total//[^0-9]/}"; total="${total:-0}"
        if [ "$total" -gt 0 ] && [ "$ready" -ge "$total" ]; then
            pass "Deployment pods ($label) Ready ($ready/$total) in $ns (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pods -n "$ns" -l "$label" 2>/dev/null || true
    fail "タイムアウト: Deployment ($label) が $timeout 秒以内に Ready にならない ($ns/$ctx)"
    return 1
}

# curl でルーティングを検証するヘルパ。
# 引数: <soft|hard> <base_url> <host_header> <path> <expected_pattern>
# soft: T4 ソフト fail (E2E_EXIT に影響しない)
# hard: T5 ハード fail (E2E_EXIT=1)
assert_route() {
    local mode="$1"
    local base_url="$2"
    local host_header="$3"
    local path="$4"
    local expected="$5"
    local url="${base_url}${path}"
    local out
    out="$(curl -s --max-time 10 -H "Host: ${host_header}" "$url" 2>&1)" || {
        if [ "$mode" = "soft" ]; then
            soft_fail "curl 失敗: $url (Host: $host_header)"
        else
            fail "curl 失敗: $url (Host: $host_header)"
        fi
        return 0
    }
    if ! echo "$out" | grep -q "$expected"; then
        echo "  レスポンス: $out"
        if [ "$mode" = "soft" ]; then
            soft_fail "ルーティング不一致: $url (Host: $host_header) — expected '$expected' not found"
        else
            fail "ルーティング不一致: $url (Host: $host_header) — expected '$expected' not found"
        fi
        return 0
    fi
    pass "route OK: $url (Host: $host_header) → contains '$expected'"
}

# ---------------------------------------------------------------------------
# HARDWARE ゲート
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-ingress は実機 (vmnet + launchd) を要するテストです。"
    echo "      KANATA_E2E_HARDWARE=1 を設定して実行してください。"
    echo "      例: KANATA_E2E_HARDWARE=1 bash e2e/e2e-ingress.sh"
    exit 0
fi

# ---------------------------------------------------------------------------
# クリーンアップ (EXIT トラップ)
# ---------------------------------------------------------------------------
cleanup() {
    if [ -n "${NO_CLEANUP:-}" ]; then
        log "NO_CLEANUP=1: クラスタを残して終了 (手動 probe 用)"
        return 0
    fi
    log "クリーンアップ中..."

    delete_cluster "$CLUSTER_NAME"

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

CTX="kanata-$CLUSTER_NAME"

# ---------------------------------------------------------------------------
# T0: 前提確認 + 冪等クリーンアップ + kubeconfig 退避 + クラスタ作成
# ---------------------------------------------------------------------------
log "T0: 前提確認 + 冪等クリーンアップ"

[ -x "$KANATA_BIN" ] \
    || { fail "T0: kanata バイナリが見つからない: $KANATA_BIN (make build を実行)"; exit 1; }

command -v kubectl >/dev/null 2>&1 \
    || { fail "T0: kubectl が見つからない"; exit 1; }

command -v curl >/dev/null 2>&1 \
    || { fail "T0: curl が見つからない"; exit 1; }

[ -f "$TRAEFIK_MANIFEST" ] \
    || { fail "T0: traefik.yaml が見つからない: $TRAEFIK_MANIFEST"; exit 1; }
[ -f "$WHOAMI_MANIFEST" ] \
    || { fail "T0: whoami.yaml が見つからない: $WHOAMI_MANIFEST"; exit 1; }
[ -f "$INGRESS_MANIFEST" ] \
    || { fail "T0: ingress.yaml が見つからない: $INGRESS_MANIFEST"; exit 1; }
[ -f "$INGRESS_CLUSTER_CONFIG" ] \
    || { fail "T0: ingress-cluster.yaml が見つからない: $INGRESS_CLUSTER_CONFIG"; exit 1; }

# 残留クラスタを削除
delete_cluster "$CLUSTER_NAME"

# kubeconfig 退避
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-ingress-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  既存 ~/.kube/config をバックアップ: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"
    log "  ~/.kube/config は存在しない (テスト後に削除)"
fi

# クラスタ作成 (ingress-cluster.yaml で extraPortMappings を有効化)
# extraPortMappings: containerPort=30080 / hostPort=8080 / listenAddress=127.0.0.1
# traefik.yaml の nodePort: 30080 と対応している。T5 の kanata exec relay 経路。
create_cluster "$CLUSTER_NAME" --config "$INGRESS_CLUSTER_CONFIG"
wait_nodes_ready "$CTX" 1

pass "T0: 前提確認 + クラスタ作成完了"

# ---------------------------------------------------------------------------
# T1: Traefik apply → Pod Ready 待ち
# ---------------------------------------------------------------------------
log "T1: Traefik apply → Pod Ready 待ち"

kubectl --context "$CTX" apply -f "$TRAEFIK_MANIFEST"
log "  traefik.yaml を apply"

wait_deploy_ready "$CTX" "kube-system" "app.kubernetes.io/name=traefik" "$POD_READY_TIMEOUT" \
    || { fail "T1: Traefik Pod が Ready にならない"; }

if [ "$E2E_EXIT" -eq 0 ]; then
    pass "T1: Traefik Pod Ready"
else
    log "T1: FAIL — 後続テストをスキップ"
fi

# ---------------------------------------------------------------------------
# T2: whoami / Ingress apply → Pod Ready 待ち
# ---------------------------------------------------------------------------
log "T2: whoami / Ingress apply → Pod Ready 待ち"

kubectl --context "$CTX" apply -f "$WHOAMI_MANIFEST"
kubectl --context "$CTX" apply -f "$INGRESS_MANIFEST"
log "  whoami.yaml / ingress.yaml を apply"

WHOAMI_FAIL=0
wait_deploy_ready "$CTX" "default" "app.kubernetes.io/name=whoami-foo" "$POD_READY_TIMEOUT" \
    || WHOAMI_FAIL=1
wait_deploy_ready "$CTX" "default" "app.kubernetes.io/name=whoami-bar" "$POD_READY_TIMEOUT" \
    || WHOAMI_FAIL=1

if [ "$WHOAMI_FAIL" -eq 0 ]; then
    pass "T2: whoami-foo / whoami-bar Pod Ready + Ingress apply 完了"
else
    fail "T2: whoami Pod が Ready にならない"
fi

# ---------------------------------------------------------------------------
# T3: LoadBalancer EXTERNAL-IP が付与されるか確認 (ハード fail)
# ---------------------------------------------------------------------------
log "T3: LoadBalancer EXTERNAL-IP 付与確認"

EXTERNAL_IP=""
LB_ELAPSED=0
log "  LoadBalancer EXTERNAL-IP が付くまで最大 ${LB_WAIT_TIMEOUT}s 待つ"
while [ "$LB_ELAPSED" -lt "$LB_WAIT_TIMEOUT" ]; do
    EXTERNAL_IP="$(kubectl --context "$CTX" get svc traefik -n kube-system \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo '')"
    if [ -z "$EXTERNAL_IP" ]; then
        # hostname フォールバック (実装依存)
        EXTERNAL_IP="$(kubectl --context "$CTX" get svc traefik -n kube-system \
            -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || echo '')"
    fi
    if [ -n "$EXTERNAL_IP" ]; then
        pass "T3: EXTERNAL-IP = $EXTERNAL_IP (elapsed ${LB_ELAPSED}s)"
        break
    fi
    sleep 5
    LB_ELAPSED=$((LB_ELAPSED + 5))
done

if [ -z "$EXTERNAL_IP" ]; then
    fail "T3: LoadBalancer EXTERNAL-IP が ${LB_WAIT_TIMEOUT}s 以内に付与されない"
    log "  現在の Service 状態:"
    kubectl --context "$CTX" get svc traefik -n kube-system 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# T4: EXTERNAL-IP 直叩き + Host ヘッダ でルーティング検証 (ソフト fail)
#
# 【注意】 T4 はソフト fail 設計。
#   host → VIP (podSubnet .200-.250) の直接到達は macOS 側の routing 設定依存であり
#   「B1 実装が正しくても host 側 route が無ければ届かない」リスクがある。
#   T4 が落ちても T5 (kanata HostPortProxy / exec relay) が通れば B2 経路は健全。
#   T4 の WARN は診断情報として残し、E2E_EXIT には影響させない。
# ---------------------------------------------------------------------------
log "T4: EXTERNAL-IP 直叩き + Host ヘッダ ルーティング検証 [ソフト fail]"

if [ -z "$EXTERNAL_IP" ]; then
    skip "T4: EXTERNAL-IP が未取得のためスキップ"
else
    LB_BASE="http://${EXTERNAL_IP}"
    log "  対象: $LB_BASE"
    log "  ※ T4 は host→VIP 直接到達の未検証リスクがあるためソフト fail (WARN 止まり)"

    # 疎通確認 (root path)
    if curl -s --max-time 10 "$LB_BASE/" >/dev/null 2>&1; then
        pass "T4-pre: $LB_BASE/ に疎通"
    else
        soft_fail "T4-pre: $LB_BASE/ に疎通できない (Traefik が応答しない)"
    fi

    # T4-1: host ベース — whoami.test → whoami-foo
    # whoami はレスポンスに "Hostname:" と pod のホスト名を含む。
    assert_route "soft" "$LB_BASE" "whoami.test" "/" "Hostname:"

    # T4-2: path ベース — routing.test/foo → whoami-foo
    assert_route "soft" "$LB_BASE" "routing.test" "/foo" "Hostname:"

    # T4-3: path ベース — routing.test/bar → whoami-bar
    assert_route "soft" "$LB_BASE" "routing.test" "/bar" "Hostname:"

    # T4-4: foo と bar が別の Pod (異なる Hostname) を返すこと
    FOO_HOSTNAME="$(curl -s --max-time 10 \
        -H "Host: routing.test" "$LB_BASE/foo" 2>/dev/null \
        | grep '^Hostname:' | awk '{print $2}' || echo '')"
    BAR_HOSTNAME="$(curl -s --max-time 10 \
        -H "Host: routing.test" "$LB_BASE/bar" 2>/dev/null \
        | grep '^Hostname:' | awk '{print $2}' || echo '')"
    if [ -n "$FOO_HOSTNAME" ] && [ -n "$BAR_HOSTNAME" ] \
        && [ "$FOO_HOSTNAME" != "$BAR_HOSTNAME" ]; then
        pass "T4-4: /foo と /bar が別 Pod にルーティング (foo=$FOO_HOSTNAME bar=$BAR_HOSTNAME)"
    else
        warn "T4-4: Hostname 比較できず (foo='$FOO_HOSTNAME' bar='$BAR_HOSTNAME')"
        warn "      whoami レスポンス形式が期待と異なる可能性。ログを確認のこと。"
        # ルーティング自体は T4-1〜T4-3 で確認済みのため soft_fail にもしない
    fi

    if [ "$T4_FAIL" -eq 0 ]; then
        pass "T4: EXTERNAL-IP 直叩きルーティング検証 完了"
    else
        warn "T4: EXTERNAL-IP 直叩きルーティング検証 WARN あり (ソフト fail — E2E_EXIT には影響しない)"
        warn "    T5 (kanata HostPortProxy) が通れば B2 経路は健全"
    fi
fi

# ---------------------------------------------------------------------------
# T5: localhost:PROXY_PORT 経由ルーティング確認 (kanata HostPortProxy = ハード fail)
#
# kanata が extraPortMappings を読み取り、host の 127.0.0.1:PROXY_PORT を listen し
# containerPort=30080 (traefik nodePort) に一致する Service を探してエンドポイント pod
# へ exec relay する。これが B2 実装の核心であり、ハード fail にする。
#
# T4 がソフト fail であるのとは対照的に、T5 は kanata 固有の実装検証ゲートである。
# T5 が落ちた場合 = B2 (HostPortProxy) が機能していないことを意味する。
# ---------------------------------------------------------------------------
log "T5: localhost:${PROXY_PORT} 経由ルーティング確認 (kanata HostPortProxy) [ハード fail]"

PF_BASE="http://127.0.0.1:${PROXY_PORT}"
log "  kanata が 127.0.0.1:${PROXY_PORT} → containerPort=30080 の Service → whoami を relay する"

# 疎通確認
if curl -s --max-time 10 "$PF_BASE/" >/dev/null 2>&1; then
    pass "T5-pre: $PF_BASE/ に疎通 (kanata HostPortProxy 経由)"
else
    fail "T5-pre: $PF_BASE/ に疎通できない (kanata HostPortProxy が応答しない)"
fi

# host ベースと path ベースを kanata HostPortProxy 経由で検証 (ハード fail)
assert_route "hard" "$PF_BASE" "whoami.test" "/" "Hostname:"
assert_route "hard" "$PF_BASE" "routing.test" "/foo" "Hostname:"
assert_route "hard" "$PF_BASE" "routing.test" "/bar" "Hostname:"

# T5 の foo/bar 別 Pod 確認
PF_FOO_HOSTNAME="$(curl -s --max-time 10 \
    -H "Host: routing.test" "$PF_BASE/foo" 2>/dev/null \
    | grep '^Hostname:' | awk '{print $2}' || echo '')"
PF_BAR_HOSTNAME="$(curl -s --max-time 10 \
    -H "Host: routing.test" "$PF_BASE/bar" 2>/dev/null \
    | grep '^Hostname:' | awk '{print $2}' || echo '')"
if [ -n "$PF_FOO_HOSTNAME" ] && [ -n "$PF_BAR_HOSTNAME" ] \
    && [ "$PF_FOO_HOSTNAME" != "$PF_BAR_HOSTNAME" ]; then
    pass "T5-4: /foo と /bar が別 Pod にルーティング (foo=$PF_FOO_HOSTNAME bar=$PF_BAR_HOSTNAME)"
else
    warn "T5-4: Hostname 比較できず (foo='$PF_FOO_HOSTNAME' bar='$PF_BAR_HOSTNAME')"
    warn "      ルーティング先の pod が 1 件のみの可能性 (ログ確認推奨)"
fi

if [ "$E2E_EXIT" -eq 0 ]; then
    pass "T5: kanata HostPortProxy 経由ルーティング検証 完了"
else
    log "T5: FAIL — kanata HostPortProxy (B2) が機能していない"
fi

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log "全テスト完了"
echo ""

# T4 ソフト fail の要約 (E2E_EXIT とは独立)
if [ "$T4_FAIL" -ne 0 ]; then
    echo -e "  ${_YELLOW}NOTE${_NC}: T4 (EXTERNAL-IP 直叩き) でソフト fail あり"
    echo "        host→VIP routing が未設定でも T5 が PASS なら B2 経路は正常です"
fi

if [ "$E2E_EXIT" -eq 0 ]; then
    echo -e "${_GREEN}=== RESULT: PASS ===${_NC}"
else
    echo -e "${_RED}=== RESULT: FAIL (E2E_EXIT=$E2E_EXIT) ===${_NC}"
fi

exit "$E2E_EXIT"
