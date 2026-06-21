import Foundation
import Logging
import SwiftkubeModel  // core.v1.Service / IntOrString は SwiftkubeModel 依存が残る

// MARK: - ProxyReconciler

/// Service + EndpointSlice キャッシュから nft ルールセットを計算し GatewayControl に push する actor。
///
/// 対象: type=ClusterIP / NodePort / LoadBalancer の Service × Ready な endpoint。
/// スコープ外(繰り延べ): ExternalName / sessionAffinity / headless / topology。
///
/// DNS 特別扱い: clusterDNS(通常 10.96.0.10)の clusterIP を持つ Service は endpoint ベースの
/// DNAT を生成せず、代わりに coreDNSIP:53 への固定 DNAT を生成する。
/// これにより CoreDNS static pod (podSubnet.4) へクエリを届ける。
///
/// NodePort/LoadBalancer 拡張:
///   NodePort  : `spec.ports[].nodePort` 番号帯(30000-32767)で `fib daddr type local` 条件付きの
///               DNAT を生成する。daddr を特定 gateway IP に固定しないのは「全 gateway に同一
///               ルールセット」前提を守るため。`fib daddr type local` により gateway VM 自身宛の
///               通信のみ DNAT し、Pod が外部 IP の同番号帯ポートへ出る通信は横取りしない。
///   LoadBalancer: clusterIP DNAT(ClusterIP と同様) + nodePort DNAT + VIP DNAT を生成する。
///               VIP は `status.loadBalancer.ingress[].ip` から読む。
///               status 未設定・空の場合は VIP 分をスキップし、次回 reconcile で乗せる。
///
/// nft ルールセット形式(アトミック自己完結な差し替えイディオム):
/// ```
/// table ip kanata_proxy
/// delete table ip kanata_proxy
/// table ip kanata_proxy {
///     chain prerouting {
///         type nat hook prerouting priority -100; policy accept;
///         # <VIP> <proto> dport <port> → ct state new でゲートし numgen inc で endpoint に DNAT (round-robin)
///         ip daddr <VIP> tcp dport <svcPort> ct state new dnat to numgen inc mod 1 map { 0 : <ep>:<targetPort> }
///     }
///     chain postrouting {
///         type nat hook postrouting priority 100; policy accept;
///         masquerade
///     }
/// }
/// ```
/// 先頭 2 行(create→delete)により `nft -f` の単一トランザクション内で旧ルールがクリアされる。
/// Service が 0 件でも完全な table/chain 骨格を生成する。
public actor ProxyReconciler {

    // MARK: Dependencies

    /// nft ルールセット適用先の gateway 群(ADR-0023 D-5 fan-out)。
    /// シングルノード時は1要素。マルチノード時は N 要素(各ノードの GatewayVM)。
    private let gatewayControls: [any GatewayControl]
    private let clusterDNS: String   // e.g. "10.96.0.10"
    private let coreDNSIP: String    // e.g. "192.168.210.4" (podSubnet.4)
    private let logger: Logger

    // MARK: - Idempotency cache

    /// 前回 applyNftRuleset に渡したルールセット文字列。
    /// 次回 reconcile 時に生成した文字列と一致すれば gRPC exec をスキップする。
    /// 初回は nil → 必ず適用。
    /// fan-out 先が N 個でも生成するルールセットは全 gateway で同一なのでキャッシュは1つ。
    private var lastAppliedRuleset: String? = nil

    // MARK: - init

    /// - Parameters:
    ///   - gatewayControls: nft ルールセットの送信先 gateway 群。全てに並行 apply する。
    ///   - clusterDNS: クラスタ DNS の ClusterIP (デフォルト: `10.96.0.10`)。
    ///     この IP を clusterIP とする Service には endpoint ベース DNAT を生成せず、
    ///     `coreDNSIP:53` への固定 DNAT を生成する。
    ///   - coreDNSIP: CoreDNS static pod の固定 IP (podSubnet の .4、例: `192.168.210.4`)。
    ///     clusterDNS 向けの DNAT 先として使う。
    ///   - logger: ロガー
    public init(
        gatewayControls: [any GatewayControl],
        clusterDNS: String = "10.96.0.10",
        coreDNSIP: String,
        logger: Logger
    ) {
        self.gatewayControls = gatewayControls
        self.clusterDNS = clusterDNS
        self.coreDNSIP = coreDNSIP
        self.logger = logger
    }

    // MARK: - Reconcile

    /// Service + EndpointSlice の全スナップショットを受け取り、nft ルールセットを計算して push する。
    ///
    /// reconcile は毎回フルセットを受け取って全文を再計算するアトミック差し替え方式。
    /// 差分計算はせず、常に `nft -f` で全ルールを上書きする。
    ///
    /// 冪等スキップ: 生成したルールセット文字列が前回適用時と同一であれば
    /// `applyNftRuleset`(GatewayVM への gRPC exec)を呼ばずスキップする。
    /// 比較キーは**出力(生成 ruleset 文字列)**であり、入力スナップショットではない。
    /// 入力比較ではマップのキー順序等で偽一致・偽不一致が起きうるため出力比較を採用。
    /// 初回(lastAppliedRuleset == nil)は必ず適用。
    public func reconcile(
        services: [String: core.v1.Service],
        endpointSlices: [String: RawEndpointSlice]
    ) async {
        let ruleset = buildNftRuleset(services: services, endpointSlices: endpointSlices)

        // 冪等スキップ: 前回と同一ルールセットなら apply を省略する
        // 全 gateway に同一ルールを push するため、ルールセット文字列1つでキャッシュが成立する。
        if ruleset == lastAppliedRuleset {
            logger.debug("ProxyReconciler: nft ruleset unchanged, skipping apply")
            return
        }

        // N 個の gateway に並行 apply する(ADR-0023 D-5 fan-out)。
        // 1つでも失敗したらキャッシュを更新しない(次回 reconcile で全 gateway に再試行する)。
        let ruleCount = ruleset.components(separatedBy: "\n").count
        var applyFailed = false
        await withTaskGroup(of: (String, Error?).self) { group in
            for gw in gatewayControls {
                let gwRef = gw
                group.addTask {
                    do {
                        try await gwRef.applyNftRuleset(ruleset)
                        return ("", nil)
                    } catch {
                        return ("\(error)", error)
                    }
                }
            }
            for await (errMsg, err) in group {
                if err != nil {
                    applyFailed = true
                    logger.error("ProxyReconciler: failed to apply nft ruleset to a gateway",
                                 metadata: ["error": .string(errMsg)])
                }
            }
        }

        if !applyFailed {
            lastAppliedRuleset = ruleset
            logger.info("ProxyReconciler: nft ruleset applied to all gateways",
                        metadata: [
                            "gateways": .stringConvertible(gatewayControls.count),
                            "rules": .stringConvertible(ruleCount),
                        ])
        }
    }

    // MARK: - nft ルールセット生成

    /// Service × EndpointSlice から nft ルールセット文字列を生成する。
    ///
    /// - Parameter services: UID → Service のキャッシュスナップショット
    /// - Parameter endpointSlices: UID → EndpointSlice のキャッシュスナップショット
    /// - Returns: `nft -f -` に渡せるルールセット全文
    public func buildNftRuleset(
        services: [String: core.v1.Service],
        endpointSlices: [String: RawEndpointSlice]
    ) -> String {
        var preroutingRules: [String] = []

        // EndpointSlice を kubernetes.io/service-name ラベルでグループ化
        // キー: "<namespace>/<service-name>"
        var slicesByService: [String: [RawEndpointSlice]] = [:]
        for slice in endpointSlices.values {
            guard
                let ns = slice.metadata.namespace,
                let svcName = slice.metadata.labels?["kubernetes.io/service-name"]
            else { continue }
            let key = "\(ns)/\(svcName)"
            slicesByService[key, default: []].append(slice)
        }

        for svc in services.values {
            guard
                let ns = svc.metadata?.namespace,
                let name = svc.metadata?.name,
                let spec = svc.spec,
                // nil は ClusterIP 扱い / NodePort / LoadBalancer を対象とする
                // ExternalName は除外(clusterIP が "None" または空になるケースは下で除外される)
                spec.type == "ClusterIP" || spec.type == nil
                    || spec.type == "NodePort" || spec.type == "LoadBalancer",
                let clusterIP = spec.clusterIP,
                !clusterIP.isEmpty,
                clusterIP != "None"                              // headless は除外
            else { continue }

            let svcType = spec.type ?? "ClusterIP"

            // clusterDNS は endpoint ベース DNAT を生成せず、coreDNSIP:53 への固定 DNAT を使う。
            // CoreDNS static pod (podSubnet.4) は vmnet セグメント内に固定 IP で存在するため、
            // GatewayVM ルート netns から UDP/TCP 53 ポートへの到達が成立する (ADR-0014 案 B と同経路)。
            // ct state new で新規コネクションのみゲート。established/related は conntrack が処理する。
            if clusterIP == clusterDNS {
                preroutingRules.append(
                    "        ip daddr \(clusterDNS) udp dport 53 ct state new dnat to \(coreDNSIP):53"
                )
                preroutingRules.append(
                    "        ip daddr \(clusterDNS) tcp dport 53 ct state new dnat to \(coreDNSIP):53"
                )
                continue
            }

            let svcKey = "\(ns)/\(name)"
            let slices = slicesByService[svcKey] ?? []

            // Ready な IPv4 endpoint アドレスを収集
            let readyAddresses: [String] = slices.flatMap { (slice: RawEndpointSlice) -> [String] in
                guard slice.addressType == "IPv4" else { return [] }
                return slice.endpoints.flatMap { ep -> [String] in
                    // conditions.ready が nil の場合は "true" と解釈 (K8s 仕様)
                    guard ep.conditions?.ready != false else { return [] }
                    return ep.addresses
                }
            }

            guard !readyAddresses.isEmpty else { continue }

            // LoadBalancer の VIP: status.loadBalancer.ingress[].ip を収集する。
            // status が未設定・空の場合はスキップ(別担当 ServiceStatusReconciler が後から書き戻す)。
            let loadBalancerVIPs: [String]
            if svcType == "LoadBalancer" {
                loadBalancerVIPs = svc.status?.loadBalancer?.ingress?.compactMap { $0.ip } ?? []
            } else {
                loadBalancerVIPs = []
            }

            // Service の各ポートに対してルールを生成
            let ports = spec.ports ?? []
            for svcPort in ports {
                let port = svcPort.port
                let protoStr = (svcPort.protocol ?? "TCP").lowercased()
                guard protoStr == "tcp" || protoStr == "udp" else {
                    // SCTP など未対応プロトコルは nft ルール生成のスコープ外としてスキップする。
                    // 無音スキップを避けるため警告ログを出す。
                    logger.warning("ProxyReconciler: 未対応プロトコルのポートをスキップ",
                                   metadata: [
                                       "proto": .string(protoStr),
                                       "port": .stringConvertible(svcPort.port),
                                   ])
                    continue
                }

                // targetPort: EndpointSlice の port リストから name で照合する
                // EndpointSlice の ports[].name は Service.ports[].name と対応する
                let targetPort = resolveTargetPort(
                    svcPortName: svcPort.name,
                    svcTargetPort: svcPort.targetPort,
                    slices: slices,
                    proto: protoStr
                )

                guard let targetPort else { continue }

                // 1. clusterIP DNAT: ClusterIP / NodePort / LoadBalancer 共通
                //    ip daddr <clusterIP> <proto> dport <port> → endpoints へ DNAT
                let clusterIPRules = buildDNATRule(
                    clusterIP: clusterIP,
                    proto: protoStr,
                    svcPort: port,
                    endpoints: readyAddresses,
                    targetPort: targetPort
                )
                preroutingRules.append(contentsOf: clusterIPRules)

                // 2. NodePort DNAT: NodePort / LoadBalancer で nodePort フィールドが設定されている場合
                //    daddr 指定なし で <proto> dport <nodePort> → endpoints へ DNAT。
                //    daddr を特定 gateway IP に固定しないのは「全 gateway に同一ルールセット」前提のため。
                //    nodePort 番号帯(30000-32767)で clusterIP port との衝突は起きない。
                if (svcType == "NodePort" || svcType == "LoadBalancer"),
                   let nodePort = svcPort.nodePort, nodePort > 0 {
                    let nodePortRules = buildNodePortDNATRule(
                        proto: protoStr,
                        nodePort: nodePort,
                        endpoints: readyAddresses,
                        targetPort: targetPort
                    )
                    preroutingRules.append(contentsOf: nodePortRules)
                }

                // 3. VIP DNAT: LoadBalancer のみ。status に VIP が設定されている場合。
                //    ip daddr <VIP> <proto> dport <port> → endpoints へ DNAT。
                //    VIP が複数ある場合は各 VIP ごとにルールを生成する。
                for vip in loadBalancerVIPs {
                    let vipRules = buildDNATRule(
                        clusterIP: vip,
                        proto: protoStr,
                        svcPort: port,
                        endpoints: readyAddresses,
                        targetPort: targetPort
                    )
                    preroutingRules.append(contentsOf: vipRules)
                }
            }
        }

        return formatRuleset(preroutingRules: preroutingRules)
    }

    // MARK: - Private helpers

    /// EndpointSlice の ports から targetPort (Int) を解決する。
    ///
    /// EndpointSlice の port エントリは Service の ports[].name と対応する。
    /// targetPort は EndpointSlice の port.port が実際のコンテナポート。
    private func resolveTargetPort(
        svcPortName: String?,
        svcTargetPort: IntOrString?,
        slices: [RawEndpointSlice],
        proto: String
    ) -> Int32? {
        // EndpointSlice の ports リストから name が一致するものを探す
        for slice in slices {
            guard let slicePorts = slice.ports else { continue }
            for ep in slicePorts {
                let epProto = (ep.protocol ?? "TCP").lowercased()
                guard epProto == proto else { continue }

                // name が一致、または両方 nil/空 のとき採用
                let nameMatch: Bool
                if let svcName = svcPortName, let epName = ep.name, !svcName.isEmpty, !epName.isEmpty {
                    nameMatch = svcName == epName
                } else {
                    nameMatch = true
                }

                if nameMatch, let p = ep.port {
                    return p
                }
            }
        }

        // EndpointSlice に port 情報がない場合、Service の targetPort をフォールバックとして使う
        // IntOrString は Codable struct。JSON 経由で数値を取り出す。
        if let targetPort = svcTargetPort,
           let data = try? JSONEncoder().encode(targetPort),
           let intVal = try? JSONDecoder().decode(Int32.self, from: data) {
            return intVal
        }

        // targetPort が named string (例: "http") かつ EndpointSlice に ports 情報がない場合、
        // ポートを解決できずスキップされる。設定ミスや EndpointSlice 遅延の可能性があるため警告を出す。
        logger.warning("ProxyReconciler: targetPort を解決できずスキップ",
                       metadata: [
                           "svcPortName": .string(svcPortName ?? "(nil)"),
                           "svcTargetPort": .string(svcTargetPort.map { "\($0)" } ?? "(nil)"),
                           "proto": .string(proto),
                       ])
        return nil
    }

    /// 1 つのポートマッピングに対する DNAT ルール文字列群を生成する。
    ///
    /// endpoint が 1 つの場合: `ct state new dnat to <ep>:<port>` を 1 要素で返す。
    ///
    /// endpoint が複数の場合: mark ベース round-robin を N+1 要素で返す。
    ///   [0] `ct state new meta mark set numgen inc mod N`
    ///       — 新規コネクションのみ mark を 0..N-1 に設定(接続ごとに 1 回)
    ///   [1..N] `ct state new meta mark <i> dnat to <ep_i>:<port>`
    ///       — mark 値ごとに対応 backend へ DNAT
    ///
    /// `dnat to numgen map {...}` 形式はゲートウェイ VM で per-connection 分散しない
    /// (ct state new 付きでも spike-gw-diag で実測確認)。
    /// numgen → mark → mark 別 dnat の 2 段方式が test1 実測で 5/5 分散した
    /// 勝ちパターン(ADR-0011 follow-up 参照)。
    private func buildDNATRule(
        clusterIP: String,
        proto: String,
        svcPort: Int32,
        endpoints: [String],
        targetPort: Int32
    ) -> [String] {
        let prefix = "        ip daddr \(clusterIP) \(proto) dport \(svcPort) ct state new"

        if endpoints.count == 1 {
            return ["\(prefix) dnat to \(endpoints[0]):\(targetPort)"]
        }

        // mark ベース round-robin: N+1 ルール
        // 1. mark set: numgen inc で mark を 0..N-1 に設定(ct state new = 新規接続のみ)
        // 2. mark 別 dnat: mark 値に対応した backend へ転送
        let n = endpoints.count
        var rules: [String] = []
        rules.append("\(prefix) meta mark set numgen inc mod \(n)")
        for (i, ep) in endpoints.enumerated() {
            rules.append("\(prefix) meta mark \(i) dnat to \(ep):\(targetPort)")
        }
        return rules
    }

    /// NodePort / LoadBalancer 用の nodePort DNAT ルール文字列群を生成する。
    ///
    /// `buildDNATRule` と異なり `ip daddr` の代わりに `fib daddr type local` 条件を使う。
    /// 理由:
    ///   - `fib daddr type local` は「宛先 IP が自ノード(gateway VM 自身)のローカルアドレス」の
    ///     場合にのみマッチする nft の fib 式。kube-proxy の KUBE-NODEPORTS チェーンが使う
    ///     iptables `-m addrtype --dst-type LOCAL` と同等。
    ///   - daddr を特定 gateway IP に固定しないため「全 gateway に同一ルールセット」前提(ADR-0023)を守れる。
    ///     各 gateway で local が個別に解決されるので、N ノード構成でも同一ルールが成立する。
    ///   - gateway VM はデフォルトゲートウェイであるため、Pod が外部ホストの nodePort 帯ポートへ
    ///     出ようとする通信も prerouting に到達する。`fib daddr type local` なしでは外部 IP:nodePort
    ///     宛の通信まで横取りして Pod 内の endpoint に化けてしまう(外部接続が壊れるバグ)。
    ///     この条件により「gateway VM 自身宛」のみ DNAT し、Pod の外部向け通信は素通りさせる。
    ///
    /// endpoint が 1 つの場合:
    ///   `fib daddr type local <proto> dport <nodePort> ct state new dnat to <ep>:<targetPort>`
    /// endpoint が複数の場合: mark ベース round-robin (N+1 要素) — buildDNATRule と同方式。
    private func buildNodePortDNATRule(
        proto: String,
        nodePort: Int32,
        endpoints: [String],
        targetPort: Int32
    ) -> [String] {
        // fib daddr type local: 宛先が自ノード(gateway VM)の IP の場合のみ DNAT する。
        // これにより Pod が外部 IP の nodePort 帯ポートへ出る通信を横取りしない。
        let prefix = "        fib daddr type local \(proto) dport \(nodePort) ct state new"

        if endpoints.count == 1 {
            return ["\(prefix) dnat to \(endpoints[0]):\(targetPort)"]
        }

        // mark ベース round-robin: N+1 ルール
        let n = endpoints.count
        var rules: [String] = []
        rules.append("\(prefix) meta mark set numgen inc mod \(n)")
        for (i, ep) in endpoints.enumerated() {
            rules.append("\(prefix) meta mark \(i) dnat to \(ep):\(targetPort)")
        }
        return rules
    }

    /// prerouting ルール群を受け取り、完全な nft ルールセット文字列にフォーマットする。
    ///
    /// アトミック自己完結な差し替えイディオムを使う:
    ///   1. `table ip kanata_proxy`           — テーブルが無ければ no-op で作成
    ///   2. `delete table ip kanata_proxy`    — 確実に削除して旧ルールをクリア
    ///   3. `table ip kanata_proxy { ... }`   — 新ルールセットで再定義
    ///
    /// `nft -f` は単一トランザクションで処理するため全体がアトミック。
    /// 初回適用(テーブル未存在)でも落ちない。
    /// Service が 0 件でも prerouting/postrouting chain を含む完全な table を必ず生成する。
    private func formatRuleset(preroutingRules: [String]) -> String {
        var lines: [String] = []
        // フェーズ 1: テーブルを確実に存在させる (未存在時の delete エラーを防ぐ)
        lines.append("table ip kanata_proxy")
        // フェーズ 2: 旧ルールを削除してクリーンな状態にする
        lines.append("delete table ip kanata_proxy")
        // フェーズ 3: 新ルールセットで再定義
        lines.append("table ip kanata_proxy {")
        lines.append("    chain prerouting {")
        lines.append("        type nat hook prerouting priority -100; policy accept;")
        for rule in preroutingRules {
            lines.append(rule)
        }
        lines.append("    }")
        lines.append("    chain postrouting {")
        lines.append("        type nat hook postrouting priority 100; policy accept;")
        lines.append("        masquerade")
        lines.append("    }")
        lines.append("}")
        return lines.joined(separator: "\n")
    }
}
