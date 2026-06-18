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
    ///   - gatewayControl: nft / DNS ゾーン適用先(GatewayVM)
    ///   - clusterDNS: クラスタ DNS の ClusterIP (デフォルト: `10.96.0.10`)
    ///   - gatewayIP: ゲートウェイ VM の IP (podSubnet の .1)
    ///   - coreDNSIP: CoreDNS static pod の固定 IP (podSubnet の .4)
    ///   - clusterDomain: DNS ドメイン (デフォルト: `cluster.local`)
    ///   - logger: ロガー
    public init(
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        gatewayControl: any GatewayControl,
        clusterDNS: String = "10.96.0.10",
        gatewayIP: String,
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
            gatewayControl: gatewayControl,
            clusterDNS: clusterDNS,
            gatewayIP: gatewayIP,
            coreDNSIP: coreDNSIP,
            logger: logger
        )
        self.dnsZoneReconciler = DnsZoneReconciler(
            gatewayControl: gatewayControl,
            clusterDomain: clusterDomain,
            logger: logger
        )
        self.logger = logger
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
    private func reconcileLoop() async {
        // Service イベント / EndpointSlice イベントを統合するための trigger ストリーム
        var triggerContinuation: AsyncStream<Void>.Continuation!
        let triggerStream = AsyncStream<Void> { triggerContinuation = $0 }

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

        // trigger が来るたびに reconcile。連続変化はまとめて処理しない
        // (nft はアトミック差し替えなので頻繁に呼んでも安全)。
        for await _ in triggerStream {
            if Task.isCancelled { break }
            await reconcileOnce()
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
