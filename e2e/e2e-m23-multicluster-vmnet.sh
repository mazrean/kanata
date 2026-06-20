#!/usr/bin/env bash
# e2e-m23-multicluster-vmnet.sh — M23 受け入れテスト: vmnet 予約をクラスタ単位に
#                                  集約し「複数クラスタ同時稼働」を可能にする再設計の検証
#
# 背景 (ADR-0022 / spike 07-m23-vmnet-census):
#   旧モデルは 1 pod = 1 shim 別プロセスで vmnet 予約を消費 → 1 クラスタ ≈ 7+N 予約。
#   macOS 26 のホスト全体の vmnet_network_create 上限は 32 (33個目で 1001=VMNET_FAILURE)。
#   M23 (案A) は per-cluster の pod-host 1 プロセスが network を 1 つ所有し全 pod VM を
#   内包する → 予約が「クラスタ単位」になり、2 クラスタ同時が余裕で成立するはず。
#   このスクリプトは「2 クラスタ同時稼働 + vmnet 枯渇なし + create→delete→create 回帰」を検証する。
#
# 検証シナリオ:
#   T0: 前提確認 + 残骸クラスタの事前削除 (冪等性) + kubeconfig 退避
#   T1: dev クラスタ create (CP ready まで BLOCK)
#   T2: test クラスタ create (CP ready まで BLOCK) ← 2 つ目作成後も dev が生きていること
#   T3: 2 クラスタ同時稼働の確認
#         - kubectl --context kanata-dev  get nodes → Ready
#         - kubectl --context kanata-test get nodes → Ready
#         - 両クラスタで get pods -A が apiserver/etcd/cm/scheduler/coredns Running
#         - kanata get clusters に dev/test 両方
#   T4: vmnet 枯渇が出ていないこと
#         - 各クラスタのログ群に 1001 / VMNET_FAILURE / exhaustion が無いことを grep で assert
#         - (任意) census spike の cap で残 headroom を測り「予約消費がクラスタ数オーダー」を補助確認
#   T5: create → delete → create 回帰 (reboot 無し)
#         - dev を delete → 同名 dev を再 create → Ready、1001 が出ないこと
#   Tn: クリーンアップ (EXIT トラップ) — 全クラスタ delete + kubeconfig 復元 + context 消失確認
#
# 自動 vs 実機分類:
#   本テストは「2 クラスタの VM を同時起動」が主眼であり、本質的に実機 (vmnet + launchd) を要する。
#   KANATA_E2E_HARDWARE=1 のときのみ実行する。未設定 (デフォルト 0) なら理由を表示して exit 0。
#   e2e-m21-multicluster.sh の HARDWARE ゲート方式を踏襲。
#
# 前提:
#   - make build 済み (または KANATA_BIN でバイナリ指定)。pod-host を含む M23 改修がビルド・署名済みであること。
#     署名: codesign --force --sign - --entitlements signing/vm.entitlements <各バイナリ>
#   - kanata-netd / pod-host は entitlement 署名済みで sudo 不要 (launchd gui/<uid> ドメイン) であること。
#     → create cluster は root 不可・sudo 不要。本スクリプトも sudo 無しで実行する。
#   - vmnet 予約に余裕があること。直前に枯渇 (1001) を踏んでいると reboot しないと回復しない。
#   - ~/.kube/config への書き込み権、/tmp 各ログへの読み取り権。
#
# 環境変数:
#   KANATA_BIN            kanata バイナリ (デフォルト: リポジトリ .build/<arch>-apple-macosx/debug/kanata)
#   CLUSTER_DEV           1 本目クラスタ名 (デフォルト: dev)
#   CLUSTER_TEST          2 本目クラスタ名 (デフォルト: test)
#   KUBE_CONFIG           マージ先 kubeconfig (デフォルト: ~/.kube/config)
#   CP_BOOT_TIMEOUT       create cluster の --timeout に渡す秒数 (デフォルト: 300)
#   CENSUS_BIN            (任意) spike-m23-vmnet-census バイナリ。設定時のみ T4 で headroom を測る
#   KANATA_E2E_HARDWARE   1 なら実行。未設定/0 ならスキップして exit 0
#
# 実行例:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/{kanata,kanata-netd,...} && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-m23-multicluster-vmnet.sh
#
# 想定所要時間: 2 クラスタの CP 起動 + 削除 + 回帰サイクルで概ね 5〜10 分 (実機 VM 起動の重さ次第)。
#
# 注意 (枯渇時 reboot リスク):
#   vmnet 予約はプロセス死で解放されない。SIGKILL されたプロセスや異常終了は予約をリークする。
#   本テストが途中で kill されると予約が残り、回復には reboot が要る場合がある。
#   trap で delete cluster --force を確実に通すことでリークを最小化するが、SIGKILL は避けること。
#
# Makefile ターゲット (配線済み):
#   make e2e-m23           — build 前提 + KANATA_E2E_HARDWARE=1 で実行
#   make e2e-m23-census    — spike-m23-census-build 込みで headroom 測定も可

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_DEV="${CLUSTER_DEV:-dev}"
CLUSTER_TEST="${CLUSTER_TEST:-test}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
CENSUS_BIN="${CENSUS_BIN:-}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"

# CP に常駐するはずの static pod (namespace kube-system)。Running を確認する対象。
CP_COMPONENTS=(apiserver etcd controller-manager scheduler coredns)

# vmnet 枯渇を示すログパターン
VMNET_EXHAUSTION_PATTERN='1001|VMNET_FAILURE|vmnet.*exhaust|network.*create.*fail|no.*headroom'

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

# 指定クラスタのログファイル群 (現状: netd と node。pod-host 統合後にパスが
# 増減しても拾えるよう glob で広く収集する) を列挙する。
cluster_logs() {
    local name="$1"
    # LaunchdManager 準拠の既知パス + 念のため name を含む /tmp ログを総当たり。
    ls -1 \
        "/tmp/kanata-netd-${name}.log" \
        "/tmp/kanata-${name}.log" \
        2>/dev/null || true
    ls -1 /tmp/kanata-*"${name}"*.log 2>/dev/null || true
}

dump_diagnostics() {
    echo ""
    echo "=== 診断情報 ==="
    for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
        echo "--- get clusters ---"
        "$KANATA_BIN" get clusters 2>/dev/null || true
        echo "--- [$c] ログ (各末尾 100 行) ---"
        # shellcheck disable=SC2207
        local logs=($(cluster_logs "$c" | sort -u))
        if [ "${#logs[@]}" -eq 0 ]; then
            echo "(ログなし: $c)"
        else
            for lf in "${logs[@]}"; do
                echo "  >>> $lf"
                tail -100 "$lf" 2>/dev/null || echo "    (読み取り不可)"
            done
        fi
        echo "--- [$c] get pods -A ---"
        kubectl --context "kanata-$c" get pods -A 2>/dev/null || echo "(到達不可)"
        echo ""
    done
    echo "--- ~/.kube/config ---"
    cat "$KUBE_CONFIG" 2>/dev/null || echo "(ファイルなし)"
    echo "--- ~/.kanata/clusters/ ---"
    ls -la "$CLUSTERS_ROOT/" 2>/dev/null || echo "(ディレクトリなし)"
    echo ""
}

# 指定クラスタのログに vmnet 枯渇の痕跡が無いことを assert
assert_no_vmnet_exhaustion() {
    local name="$1"
    local ctx="$2"   # 何のフェーズでのチェックかを表す文脈文字列
    # shellcheck disable=SC2207
    local logs=($(cluster_logs "$name" | sort -u))
    if [ "${#logs[@]}" -eq 0 ]; then
        log "  WARN: [$name] のログが見つからない — 枯渇チェックをスキップ ($ctx)"
        return 0
    fi
    local hit
    for lf in "${logs[@]}"; do
        if hit="$(grep -nE "$VMNET_EXHAUSTION_PATTERN" "$lf" 2>/dev/null)"; then
            echo "  検出ログ: $lf"
            echo "$hit" | head -20
            fail "vmnet 枯渇の痕跡を検出 [$name] ($ctx): $lf"
        fi
    done
    pass "[$name] vmnet 枯渇 (1001/VMNET_FAILURE) なし ($ctx) — ログ ${#logs[@]} 本確認"
}

# 指定クラスタの Node が Ready かつ CP コンポーネントが Running であることを assert
assert_cluster_healthy() {
    local name="$1"
    local ctx="kanata-$name"

    kubectl --context "$ctx" cluster-info --request-timeout=10s >/dev/null 2>&1 \
        || fail "[$name] cluster-info に到達不可 ($ctx)"

    local ready
    ready="$(kubectl --context "$ctx" get nodes --no-headers 2>/dev/null | grep -c 'Ready' || true)"
    [ "$ready" -ge 1 ] \
        || fail "[$name] Node が Ready でない (Ready 行数=$ready)"

    # CP static pod が全て Running か確認
    local pods
    pods="$(kubectl --context "$ctx" get pods -A --no-headers 2>/dev/null || true)"
    echo "$pods" | sed 's/^/    /'
    local comp
    for comp in "${CP_COMPONENTS[@]}"; do
        # pod 行が存在しない = CP コンポーネントが起動すらしていない → FAIL
        if ! echo "$pods" | grep -qi -- "$comp"; then
            fail "[$name] CP コンポーネント '$comp' に該当する pod 行が存在しない (起動していない可能性)"
        fi
        # コンポーネント名を含む pod 行が Running であること (名前は kube-apiserver-... 等の派生を許容)
        if echo "$pods" | grep -i -- "$comp" | grep -qiv 'Running'; then
            # Running 以外の行があれば、その行が本当に該当 comp かを示して fail
            echo "$pods" | grep -i -- "$comp" | grep -iv 'Running' | sed 's/^/    NOT-RUNNING: /'
            fail "[$name] CP コンポーネント '$comp' に Running でない pod がある"
        fi
    done
    pass "[$name] Node Ready + CP コンポーネント Running ($ctx)"
}

# census spike が指定されていれば現在の vmnet 残 headroom を測って表示 (任意・診断用)
# 第2引数に最小 headroom 閾値を渡すと定量アサートも行う (例: assert_vmnet_headroom 20)
VMNET_HEADROOM_MIN="${VMNET_HEADROOM_MIN:-20}"
report_vmnet_headroom() {
    local phase="$1"
    local min_headroom="${2:-}"   # 空なら表示のみ (アサートなし)
    if [ -z "$CENSUS_BIN" ] || [ ! -x "$CENSUS_BIN" ]; then
        log "  (CENSUS_BIN 未指定) headroom 測定をスキップ ($phase) — 定量アサートなし"
        return 0
    fi
    log "  (任意) census cap で残 headroom を測定 ($phase)"
    # cap は「成功する限り vmnet_network_create を繰り返し 32 で 1001 になる個数」を数える。
    # 2 クラスタ稼働中に走らせると、その時点の残 headroom (=32 - 既消費) が cap 値として出る。
    # これが「クラスタ数オーダーでしか減っていない (VM 数オーダーでない)」ことの補助証拠になる。
    # 注意: census 自身が予約を取り CFRelease で返すまでの間 headroom を一時消費するため、
    #       本番クラスタ稼働中の実行は残量に十分マージンがある時のみ。枯渇寸前では走らせないこと。
    local cap_output
    cap_output="$("$CENSUS_BIN" cap 2>&1)" || true
    echo "$cap_output" | tail -5 | sed 's/^/    /'
    if [ -n "$min_headroom" ]; then
        # cap 出力の最終数値行を headroom として取り出す
        local headroom
        headroom="$(echo "$cap_output" | grep -oE '[0-9]+' | tail -1 || echo "")"
        if [ -z "$headroom" ]; then
            log "  WARN: headroom 数値を census 出力から取得できなかった ($phase) — アサートをスキップ"
        elif [ "$headroom" -lt "$min_headroom" ]; then
            fail "[$phase] vmnet headroom が不足: headroom=$headroom < min=$min_headroom (枯渇リスク)"
        else
            pass "[$phase] vmnet headroom=$headroom >= min=$min_headroom (枯渇していない)"
        fi
    fi
}

create_cluster() {
    local name="$1"
    log "  create cluster $name (CP ready まで BLOCK, timeout=${CP_BOOT_TIMEOUT}s)"
    "$KANATA_BIN" create cluster "$name" --timeout "$CP_BOOT_TIMEOUT" \
        || fail "create cluster $name がタイムアウトまたはエラー"
    [ -f "$CLUSTERS_ROOT/$name/cluster.json" ] \
        || fail "create cluster $name 後に cluster.json が無い"
    grep -q "kanata-$name" "$KUBE_CONFIG" \
        || fail "~/.kube/config に context kanata-$name が追記されていない"
}

delete_cluster() {
    local name="$1"
    log "  delete cluster $name --force"
    "$KANATA_BIN" delete cluster "$name" --force \
        || fail "delete cluster $name が失敗"
    [ ! -d "$CLUSTERS_ROOT/$name" ] \
        || fail "delete 後も stateDir が残っている: $CLUSTERS_ROOT/$name"
}

# ---------------------------------------------------------------------------
# SIGKILL 厳禁: vmnet 予約はプロセスの graceful 終了でのみ解放される。
# kill -9 / SIGKILL でプロセスを強制終了すると予約がシステムに残留し、
# reboot するまで回収されない。このスクリプトでは SIGKILL を一切使わない。
# EXIT / SIGINT / SIGTERM トラップで必ず "kanata delete cluster --force" (graceful) を通す。
# ---------------------------------------------------------------------------
cleanup() {
    log "クリーンアップ中..."
    for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
        if [ -d "$CLUSTERS_ROOT/$c" ]; then
            log "  クラスタ削除 (graceful): $c"
            # --force は graceful 停止 + stateDir 削除を行う。SIGKILL は使わない。
            # 失敗しても他クラスタのリークを最小化するため次のクラスタへ続ける。
            "$KANATA_BIN" delete cluster "$c" --force 2>/dev/null || true
        fi
    done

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
# EXIT / SIGINT / SIGTERM で graceful cleanup を保証する。SIGKILL はトラップできないため、
# このスクリプトを kill する際は SIGTERM (kill <pid>) のみ使うこと。
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# HARDWARE ゲート
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-m23 は実機 (vmnet + launchd で 2 クラスタの VM を同時起動) を要するテストです。"
    echo "      KANATA_E2E_HARDWARE=1 を設定して実行してください。"
    echo "      例: KANATA_E2E_HARDWARE=1 bash e2e/e2e-m23-multicluster-vmnet.sh"
    exit 0
fi

# ---------------------------------------------------------------------------
# T0: 前提確認 + 残骸削除 + kubeconfig 退避
# ---------------------------------------------------------------------------
log "T0: 前提確認 + 冪等クリーンアップ"

[ -x "$KANATA_BIN" ] \
    || fail "T0: kanata バイナリが見つからない: $KANATA_BIN (make build を実行してください)"

command -v kubectl >/dev/null 2>&1 \
    || fail "T0: kubectl が見つからない"

# 残留クラスタ (dev/test) を事前削除 — 前回の残骸があると同名 create が衝突するため
for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
    if [ -d "$CLUSTERS_ROOT/$c" ]; then
        log "  残留クラスタを削除: $c"
        "$KANATA_BIN" delete cluster "$c" --force 2>/dev/null || rm -rf "$CLUSTERS_ROOT/$c"
    fi
done

# 古いログを truncate — launchd の StandardOut/Err ログは実行ごとに「追記」されるため、
# 前回 run の 1001/VMNET_FAILURE 等が残っていると assert_no_vmnet_exhaustion が
# 今回の健全な run でも誤検出する。各クラスタの既知ログを空にしてから始める。
# (このタイミングではクラスタ未起動なので truncate は安全)
for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
    # shellcheck disable=SC2207
    old_logs=($(cluster_logs "$c" | sort -u))
    for lf in "${old_logs[@]}"; do
        : > "$lf" 2>/dev/null || true
    done
done

# ~/.kube/config を退避 (テスト後復元)
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-m23-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  既存 ~/.kube/config をバックアップ: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"   # 空 = テスト後に削除する印
    log "  ~/.kube/config は存在しない (テスト後に削除する)"
fi

report_vmnet_headroom "T0 開始時 (クラスタ 0 本)"
pass "T0: 前提確認完了"

# ---------------------------------------------------------------------------
# T1: dev クラスタ create
# ---------------------------------------------------------------------------
log "T1: dev クラスタ作成"
create_cluster "$CLUSTER_DEV"
assert_cluster_healthy "$CLUSTER_DEV"
assert_no_vmnet_exhaustion "$CLUSTER_DEV" "T1 dev create 直後"
pass "T1: dev クラスタ作成・CP Ready"

# ---------------------------------------------------------------------------
# T2: test クラスタ create (2 つ目作成後も dev が落ちないことが主眼)
# ---------------------------------------------------------------------------
log "T2: test クラスタ作成 (2 クラスタ目)"
create_cluster "$CLUSTER_TEST"
assert_cluster_healthy "$CLUSTER_TEST"
assert_no_vmnet_exhaustion "$CLUSTER_TEST" "T2 test create 直後"

# ★ 主眼: 2 つ目を立てても 1 つ目 (dev) が生き続けていること
log "  2 つ目作成後、1 つ目 (dev) がまだ健全であることを再確認"
assert_cluster_healthy "$CLUSTER_DEV"
assert_no_vmnet_exhaustion "$CLUSTER_DEV" "T2 test 作成後の dev 再確認"
pass "T2: test クラスタ作成・両クラスタ健全 (同時稼働成立)"

# ---------------------------------------------------------------------------
# T3: 2 クラスタ同時稼働の総合確認
# ---------------------------------------------------------------------------
log "T3: 2 クラスタ同時稼働の総合確認"

GET_OUTPUT="$("$KANATA_BIN" get clusters)"
echo "$GET_OUTPUT"
echo "$GET_OUTPUT" | grep -q "$CLUSTER_DEV"  || fail "T3: get clusters に $CLUSTER_DEV が無い"
echo "$GET_OUTPUT" | grep -q "$CLUSTER_TEST" || fail "T3: get clusters に $CLUSTER_TEST が無い"

# 両 context が kubeconfig に共存
grep -q "kanata-$CLUSTER_DEV"  "$KUBE_CONFIG" || fail "T3: context kanata-$CLUSTER_DEV が無い"
grep -q "kanata-$CLUSTER_TEST" "$KUBE_CONFIG" || fail "T3: context kanata-$CLUSTER_TEST が無い"

report_vmnet_headroom "T3 (2 クラスタ稼働中)" "$VMNET_HEADROOM_MIN"
pass "T3: get clusters に両クラスタ・両 context 共存・両 CP 健全"

# ---------------------------------------------------------------------------
# T4: vmnet 枯渇が出ていないこと (2 クラスタ稼働中の最終確認)
# ---------------------------------------------------------------------------
log "T4: vmnet 枯渇 (1001 / VMNET_FAILURE) が両クラスタのログに無いこと"
assert_no_vmnet_exhaustion "$CLUSTER_DEV"  "T4 2 クラスタ稼働中"
assert_no_vmnet_exhaustion "$CLUSTER_TEST" "T4 2 クラスタ稼働中"
echo "  補足: M23 (案A) では予約は network = クラスタ単位。census cap を CENSUS_BIN で渡すと"
echo "        2 クラスタ稼働中の残 headroom が測れ、'予約消費がクラスタ数オーダー (VM 数オーダーでない)'"
echo "        を補助確認できる (上限 32 に対し 2 クラスタ稼働中の cap が ~30 前後に留まることを期待)。"
pass "T4: 2 クラスタ稼働中、両クラスタとも vmnet 枯渇なし"

# ---------------------------------------------------------------------------
# T5: create → delete → create 回帰 (reboot 無し / vmnet リークなし)
# ---------------------------------------------------------------------------
log "T5: dev で create → delete → create を 1 サイクル (reboot 無しで回ること)"

delete_cluster "$CLUSTER_DEV"

# delete 後、test は引き続き健全であること (片方の delete が他方を巻き込まない)
log "  dev 削除後、test がまだ健全であることを確認"
assert_cluster_healthy "$CLUSTER_TEST"

# 同名 dev を再作成 — 予約が解放されていれば reboot 無しで通る
create_cluster "$CLUSTER_DEV"
assert_cluster_healthy "$CLUSTER_DEV"
assert_no_vmnet_exhaustion "$CLUSTER_DEV" "T5 dev 再作成後 (リークなし)"

# 再作成後も test が健全 = 同時稼働がサイクル後も維持される
assert_cluster_healthy "$CLUSTER_TEST"
report_vmnet_headroom "T5 dev 再作成後 (2 クラスタ稼働)" "$VMNET_HEADROOM_MIN"
pass "T5a: dev create→delete→create が reboot 無しで成功・vmnet リークなし"

# T5b: test 側の対称サイクル — test を delete して再作成し、dev が落ちないことを確認
log "T5b: test で create → delete → create を 1 サイクル (対称回帰)"

delete_cluster "$CLUSTER_TEST"

# delete 後、dev は引き続き健全であること (片方の delete が他方を巻き込まない)
log "  test 削除後、dev がまだ健全であることを確認"
assert_cluster_healthy "$CLUSTER_DEV"

# 同名 test を再作成 — 予約が解放されていれば reboot 無しで通る
create_cluster "$CLUSTER_TEST"
assert_cluster_healthy "$CLUSTER_TEST"
assert_no_vmnet_exhaustion "$CLUSTER_TEST" "T5b test 再作成後 (リークなし)"

# 再作成後も dev が健全 = サイクル後も同時稼働が維持される
assert_cluster_healthy "$CLUSTER_DEV"
report_vmnet_headroom "T5b test 再作成後 (2 クラスタ稼働)" "$VMNET_HEADROOM_MIN"
pass "T5: dev/test 両サイクル完了・reboot 無しで vmnet リークなし"

# ---------------------------------------------------------------------------
# T6: 後始末の検証 (明示削除 → context 消失)。最終クリーンアップは trap も担う
# ---------------------------------------------------------------------------
log "T6: 明示削除 → kubeconfig から context が消えること"

delete_cluster "$CLUSTER_DEV"
delete_cluster "$CLUSTER_TEST"

# 両 context が消えていること
# \b はツール・OS 間で動作が不安定なため、kubeconfig の name フィールド境界でマッチする。
# YAML の context エントリは "  name: kanata-<name>" 形式なので、
# "name: kanata-<clusterName>" の行が残っていないことを確認する (前後スペース・コロン付き)。
for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
    if grep -E "(^|[[:space:]])name:[[:space:]]+kanata-${c}([[:space:]]|$)" "$KUBE_CONFIG" 2>/dev/null; then
        fail "T6: ~/.kube/config から context kanata-$c が消えていない"
    fi
done
report_vmnet_headroom "T6 (全クラスタ削除後 — headroom が T0 並みに回復しているはず)"
pass "T6: 両クラスタ削除・context 消失確認"

# ---------------------------------------------------------------------------
# 完了
# ---------------------------------------------------------------------------
log "全テスト完了"
echo ""
echo "=== RESULT: PASS ==="
