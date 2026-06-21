import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - ServiceProxyController

/// Service + EndpointSlice の watch ループを起動し、変化のたびに
/// ProxyReconciler(nft) と DnsZoneReconciler(CoreDNS hosts) を reconcile する
/// オーケストレータ。
///
/// 起動フロー:
///   1. ServiceInformer / EndpointSliceInformer を子タスクで run()
///   2. 両 informer のイベントストリームを select して変化を検知
///   3. 変化のたびに両スナップショットを取得して proxyReconciler / dnsZoneReconciler を呼ぶ
///   4. 初回 relist 完了後に初期 reconcile を実行してルールを確立する
///
/// マルチノード fan-out (ADR-0023 D-5):
///   informer は1セット(クラスタ単位)。生成した nft ルールセットは N 個の gateway へ並行 apply。
///   DNS zone は CoreDNS が1インスタンスのためクラスタ単位で1回だけ適用(先頭 gateway を使用)。
///
/// キャンセル: Task キャンセル伝播で子タスクが終了する。
public actor ServiceProxyController {

    // MARK: - Dependencies

    private let serviceInformer: ServiceInformer
    private let endpointSliceInformer: EndpointSliceInformer
    private let proxyReconciler: ProxyReconciler
    private let dnsZoneReconciler: DnsZoneReconciler
    private let logger: Logger

    // MARK: - AsyncStream handles (イベント通知用)

    private let serviceStream: AsyncStream<ServiceWatchEvent>
    private let endpointSliceStream: AsyncStream<EndpointSliceWatchEvent>

    // MARK: - init

    /// - Parameters:
    ///   - serviceClient: K8s Service API クライアント
    ///   - endpointSliceClient: K8s EndpointSlice API クライアント
    ///   - gatewayControls: nft ルールセット適用先(各ノードの GatewayVM)。
    ///     nft は全 gateway へ並行 fan-out する。DNS zone は先頭要素のみ(CoreDNS は1インスタンス)。
    ///     後方互換のため単一 gateway を渡す便宜 init も提供する。
    ///   - clusterDNS: クラスタ DNS の ClusterIP (デフォルト: `10.96.0.10`)
    ///   - coreDNSIP: CoreDNS static pod の固定 IP (podSubnet の .4)
    ///   - clusterDomain: DNS ドメイン (デフォルト: `cluster.local`)
    ///   - logger: ロガー
    public init(
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        gatewayControls: [any GatewayControl],
        clusterDNS: String = "10.96.0.10",
        coreDNSIP: String,
        clusterDomain: String = "cluster.local",
        logger: Logger
    ) {
        var svcContinuation: AsyncStream<ServiceWatchEvent>.Continuation!
        let svcStream = AsyncStream<ServiceWatchEvent> { svcContinuation = $0 }

        var epsContinuation: AsyncStream<EndpointSliceWatchEvent>.Continuation!
        let epsStream = AsyncStream<EndpointSliceWatchEvent> { epsContinuation = $0 }

        self.serviceStream = svcStream
        self.endpointSliceStream = epsStream

        self.serviceInformer = ServiceInformer(
            serviceClient: serviceClient,
            logger: logger,
            eventContinuation: svcContinuation
        )
        self.endpointSliceInformer = EndpointSliceInformer(
            endpointSliceClient: endpointSliceClient,
            logger: logger,
            eventContinuation: epsContinuation
        )
        self.proxyReconciler = ProxyReconciler(
            gatewayControls: gatewayControls,
            clusterDNS: clusterDNS,
            coreDNSIP: coreDNSIP,
            logger: logger
        )
        // DNS zone は CoreDNS が1インスタンスのため先頭 gateway だけを使う。
        // gateway が0件の場合は NoopGatewayControl を使う(後方互換)。
        self.dnsZoneReconciler = DnsZoneReconciler(
            gatewayControl: gatewayControls.first ?? NoopGatewayControl(),
            clusterDomain: clusterDomain,
            logger: logger
        )
        self.logger = logger
    }

    /// 後方互換: 単一 GatewayControl を受け取る便宜イニシャライザ。
    public init(
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        gatewayControl: any GatewayControl,
        clusterDNS: String = "10.96.0.10",
        coreDNSIP: String,
        clusterDomain: String = "cluster.local",
        logger: Logger
    ) {
        self.init(
            serviceClient: serviceClient,
            endpointSliceClient: endpointSliceClient,
            gatewayControls: [gatewayControl],
            clusterDNS: clusterDNS,
            coreDNSIP: coreDNSIP,
            clusterDomain: clusterDomain,
            logger: logger
        )
    }

    // MARK: - run

    /// 制御ループを起動する。Task がキャンセルされるまで実行し続ける。
    ///
    /// - informer run ループを並行子タスクとして起動
    /// - Service / EndpointSlice どちらかのイベントが来たら両スナップショットで reconcile
    public func run() async {
        logger.info("ServiceProxyController: starting")

        await withTaskGroup(of: Void.self) { group in
            // 子タスク 1: ServiceInformer
            group.addTask { [self] in
                await serviceInformer.run()
            }
            // 子タスク 2: EndpointSliceInformer
            group.addTask { [self] in
                await endpointSliceInformer.run()
            }
            // 子タスク 3: イベント駆動 reconcile ループ
            group.addTask { [self] in
                await reconcileLoop()
            }
        }

        logger.info("ServiceProxyController: stopped")
    }

    // MARK: - Private

    /// Service / EndpointSlice のどちらかが変化したら reconcile する。
    /// AsyncStream を `merge` する代わりに、両ストリームを非同期タスクで購読して
    /// 共有チャネルに通知する方式を使う。
    ///
    /// debounce/coalesce: トリガーを受けたら 500ms の drain 窓(sleep)を設け、
    /// その間に来た追加トリガーをまとめて 1 回の reconcileOnce にまとめる。
    ///
    /// 取りこぼし防止の仕組み:
    ///   - triggerStream は AsyncStream のバッファ付きキューとして機能する。
    ///   - sleep 中に yield されたトリガーはバッファに積まれる。
    ///   - reconcileOnce 完了後、for await の次イテレーションが積まれたトリガーを
    ///     順番に処理するため、最終状態への収束が保証される。
    ///   - 連続する複数トリガーは sleep 窓でまとめて消費される(先頭のトリガーで
    ///     sleep 開始、sleep 中のトリガーは for await の後続イテレーションに残る)。
    ///     後続イテレーションも同様に sleep + reconcile するため重複 reconcile は
    ///     発生するが、ProxyReconciler の冪等スキップで実際の gRPC exec は抑制される。
    private func reconcileLoop() async {
        // Service イベント / EndpointSlice イベントを統合するための trigger ストリーム。
        // bufferingNewest(1): sleep 中に来た複数トリガーは最新 1 件に圧縮される。
        // これにより sleep 窓で連続トリガーを 1 回の reconcile にまとめる効果が得られる。
        var triggerContinuation: AsyncStream<Void>.Continuation!
        let triggerStream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { triggerContinuation = $0 }

        // Service イベントを trigger に変換するサブタスク
        let svcTask = Task { [self] in
            for await _ in serviceStream {
                triggerContinuation.yield(())
                if Task.isCancelled { break }
            }
            triggerContinuation.finish()
        }

        // EndpointSlice イベントを trigger に変換するサブタスク
        let epsTask = Task { [self] in
            for await _ in endpointSliceStream {
                triggerContinuation.yield(())
                if Task.isCancelled { break }
            }
            // どちらかが finish しても trigger を閉じない(もう一方が続く)
        }

        defer {
            svcTask.cancel()
            epsTask.cancel()
        }

        // trigger が来たら 500ms 待ってその間の連続トリガーを drain する。
        // その後 reconcileOnce を 1 回実行して最新スナップショットに収束させる。
        // ProxyReconciler の冪等スキップにより、内容が変化していない場合は
        // gRPC exec は走らないため、drain 後に残ったトリガーによる重複 reconcile は無害。
        for await _ in triggerStream {
            if Task.isCancelled { break }

            // drain 窓: 500ms 待つ間に来た追加トリガーはバッファに積まれ、
            // このイテレーション内では消費されない。
            // → sleep 後に reconcileOnce を 1 回だけ実行し最新状態に収束。
            try? await Task.sleep(for: .milliseconds(500))

            if Task.isCancelled { break }
            await reconcileOnce()

            // sleep 中に積まれた残りのトリガーは for await の後続イテレーションで処理される。
            // 後続イテレーションも同様に sleep + reconcileOnce を行う。
            // 冪等スキップが有効なため、変化のない reconcile は gRPC exec を発生させない。
        }
    }

    private func reconcileOnce() async {
        let services = await serviceInformer.snapshot()
        let slices = await endpointSliceInformer.snapshot()
        logger.debug("ServiceProxyController: reconcile 実行",
                     metadata: [
                         "services": .stringConvertible(services.count),
                         "slices": .stringConvertible(slices.count),
                     ])
        await proxyReconciler.reconcile(services: services, endpointSlices: slices)
        await dnsZoneReconciler.reconcile(services: services)
    }
}
