import Foundation
import Logging
import SwiftkubeModel

// MARK: - DnsZoneReconciler

/// Service キャッシュから CoreDNS 用ゾーンデータを生成し GatewayControl に push する actor。
///
/// 生成するレコード:
/// - `<svc>.<ns>.svc.cluster.local` → ClusterIP (FQDN のみ)
///
/// 短縮名(`<svc>.<ns>` 等)は Pod の resolv.conf `search` ドメインがクライアント側で展開するため
/// CoreDNS 側は出力しない。
///
/// kube-dns (10.96.0.10) も通常の ClusterIP Service として含まれるため、
/// 特別扱いは不要。Service キャッシュに存在すれば自動的に生成される。
///
/// スコープ外(繰り延べ): SRV レコード / headless サービス / PTR レコード / ExternalName。
///
/// 生成形式: CoreDNS `hosts` プラグインが読む /etc/hosts 互換形式(全置換・冪等)。
/// CoreDNS Corefile 側は `hosts /etc/coredns/cluster.hosts { ttl 30; reload 5s; fallthrough }` で受ける。
/// ```
/// 10.96.1.1 my-svc.default.svc.cluster.local
/// 10.96.1.2 other-svc.kube-system.svc.cluster.local
/// ```
public actor DnsZoneReconciler {

    // MARK: Dependencies

    private let gatewayControl: any GatewayControl
    private let clusterDomain: String
    private let logger: Logger

    // MARK: - init

    /// - Parameters:
    ///   - gatewayControl: ゾーンデータの送信先
    ///   - clusterDomain: クラスタのドメイン名 (デフォルト: `cluster.local`)
    ///   - logger: ロガー
    public init(
        gatewayControl: any GatewayControl,
        clusterDomain: String = "cluster.local",
        logger: Logger
    ) {
        self.gatewayControl = gatewayControl
        self.clusterDomain = clusterDomain
        self.logger = logger
    }

    // MARK: - Reconcile

    /// Service スナップショットを受け取り、DNS ゾーンデータを計算して push する。
    ///
    /// 毎回フルセットを受け取って全文を再計算するアトミック差し替え方式。
    /// Service の追加・変更・削除どれが起きても全体を再生成して applyDNSZone を呼ぶ。
    public func reconcile(services: [String: core.v1.Service]) async {
        let zoneData = buildZoneData(services: services)
        do {
            try await gatewayControl.applyDNSZone(zoneData)
            logger.info("DnsZoneReconciler: DNS zone applied",
                        metadata: ["records": .stringConvertible(countRecords(zoneData))])
        } catch {
            logger.error("DnsZoneReconciler: failed to apply DNS zone",
                         metadata: ["error": .string("\(error)")])
        }
    }

    // MARK: - ゾーンデータ生成

    /// Service スナップショットから CoreDNS hosts 形式のゾーンデータを生成する。
    ///
    /// - Parameter services: UID → Service のキャッシュスナップショット
    /// - Returns: CoreDNS `hosts` プラグインに渡せる /etc/hosts 互換形式の文字列
    public func buildZoneData(services: [String: core.v1.Service]) -> String {
        var lines: [String] = []

        // 決定論的な出力順序のため、ソートして処理する
        let sortedServices = services.values.sorted {
            let key0 = "\($0.metadata?.namespace ?? "").\($0.metadata?.name ?? "")"
            let key1 = "\($1.metadata?.namespace ?? "").\($1.metadata?.name ?? "")"
            return key0 < key1
        }

        for svc in sortedServices {
            guard
                let ns = svc.metadata?.namespace,
                let name = svc.metadata?.name,
                let spec = svc.spec,
                let clusterIP = spec.clusterIP,
                !clusterIP.isEmpty,
                clusterIP != "None"         // headless は除外
            else { continue }

            // type=ExternalName は ClusterIP を持たないため除外される(上の clusterIP チェックで弾かれる)
            // ClusterIP が空文字または "None" 以外は ClusterIP / NodePort / LoadBalancer のいずれか

            let fqdn = "\(name).\(ns).svc.\(clusterDomain)"
            lines.append("\(clusterIP) \(fqdn)")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Private helpers

    private func countRecords(_ zoneData: String) -> Int {
        zoneData.isEmpty ? 0 : zoneData.components(separatedBy: "\n").filter { !$0.isEmpty }.count
    }
}
