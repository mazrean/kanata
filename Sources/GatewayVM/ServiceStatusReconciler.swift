// Sources/GatewayVM/ServiceStatusReconciler.swift
//
// クラウドコントローラ相当。type=LoadBalancer の Service に VIP を採番し、
// status.loadBalancer.ingress に書き戻す。
//
// 責務:
//   - ServiceInformer からのイベントを購読する
//   - status.loadBalancer.ingress が空の LoadBalancer Service を見つけたら
//     VIPAllocator から未使用 VIP を採番する
//   - /api/v1/namespaces/<ns>/services/<name>/status に
//     strategic-merge-patch で書き戻す (NodeController パターン: 409 リトライ)
//   - Service 削除時は VIP を解放してプールに戻す
//   - 既に VIP 採番済み (status.loadBalancer.ingress 設定済み) の Service は冪等スキップ
//
// スコープ外:
//   - gateway VM への VIP 付与 (ip addr add) ← B1a(ProxyReconciler) 担当
//   - nft DNAT ルール生成 ← ProxyReconciler 担当
//
// 参照: docs/adr/ADR-0024-loadbalancer-vip.md (未作成; 実装先行)

import Foundation
import KanataCore
import Logging
import SwiftkubeModel

// MARK: - ServiceStatusReconcilerError

enum ServiceStatusReconcilerError: Error, CustomStringConvertible {
    case vipPoolExhausted
    case missingResourceVersion(namespace: String, name: String)
    case patchFailed(namespace: String, name: String, statusCode: Int)

    var description: String {
        switch self {
        case .vipPoolExhausted:
            return "ServiceStatusReconciler: VIP プールが枯渇しました"
        case .missingResourceVersion(let ns, let name):
            return "ServiceStatusReconciler: resourceVersion が取得できません (\(ns)/\(name))"
        case .patchFailed(let ns, let name, let code):
            return "ServiceStatusReconciler: status PATCH が失敗 (\(ns)/\(name)) statusCode=\(code)"
        }
    }
}

// MARK: - ServiceStatusReconciler

/// LoadBalancer VIP ライフサイクルを管理する actor (クラウドコントローラ相当)。
///
/// - `run()` を呼ぶと ServiceInformer を起動し、イベント駆動で VIP 採番・解放を行う。
/// - 起動は C1(結線)担当が `Task { await reconciler.run() }` で行う。
/// - `subnet` / `vipStart` / `vipEnd` は init で受け取り、VIPAllocator に渡す。
///
/// ## status PATCH フォーマット
///
/// path: `GET /api/v1/namespaces/<ns>/services/<name>` → resourceVersion 取得
///       `PATCH /api/v1/namespaces/<ns>/services/<name>/status`
/// content-type: `application/strategic-merge-patch+json`
/// body:
/// ```json
/// {
///   "metadata": { "resourceVersion": "<rv>" },
///   "status": {
///     "loadBalancer": {
///       "ingress": [{ "ip": "<VIP>" }]
///     }
///   }
/// }
/// ```
///
/// 409 Conflict が返った場合は GET → PATCH を最大 5 回リトライする。
public actor ServiceStatusReconciler {

    // MARK: - 依存

    private let serviceClient: any K8sServiceClient
    private let rawRestClient: any RawRestClient
    private let logger: Logger

    /// VIP 集合が変化した (採番/解放) 後に呼ばれるコールバック。
    /// control-plane gateway への ip addr add (B1a) を繋ぐために C1(結線) が渡す。
    /// デフォルト nil = 後方互換 (コールバックなし)。
    private let onVIPsChanged: (@Sendable ([String]) async -> Void)?

    // MARK: - 状態

    /// VIP 採番器
    private var vipAllocator: VIPAllocator

    /// Service UID → 採番済み VIP のマッピング
    /// 削除時の解放と冪等チェックに使う
    private var uidToVIP: [String: String] = [:]

    // MARK: - AsyncStream ハンドル

    private let serviceStream: AsyncStream<ServiceWatchEvent>
    private let serviceInformer: ServiceInformer

    // MARK: - 定数

    private static let maxRetries = 5

    // MARK: - init

    /// - Parameters:
    ///   - serviceClient:   K8s Service API クライアント (list + watch)
    ///   - rawRestClient:   status PATCH 用の raw REST クライアント
    ///   - subnet:          podSubnet 文字列 ("192.168.<N>.0" 形式)
    ///   - vipStart:        VIP プール末尾オクテットの開始値 (デフォルト: 200)
    ///   - vipEnd:          VIP プール末尾オクテットの終了値 (デフォルト: 250)
    ///   - onVIPsChanged:   VIP 集合が変化したとき現在の全 VIP リストで呼ばれるコールバック。
    ///                      nil(デフォルト)なら何もしない(後方互換)。
    ///                      C1(結線) は control-plane gateway への applyVirtualIPs を渡す。
    ///   - logger:          ロガー
    public init(
        serviceClient: any K8sServiceClient,
        rawRestClient: any RawRestClient,
        subnet: String,
        vipStart: Int = 200,
        vipEnd: Int = 250,
        onVIPsChanged: (@Sendable ([String]) async -> Void)? = nil,
        logger: Logger
    ) {
        self.rawRestClient = rawRestClient
        self.logger = logger
        self.onVIPsChanged = onVIPsChanged
        self.vipAllocator = VIPAllocator(subnet: subnet, start: vipStart, end: vipEnd)

        // ServiceInformer 用のストリームを用意する
        var continuation: AsyncStream<ServiceWatchEvent>.Continuation!
        let stream = AsyncStream<ServiceWatchEvent> { continuation = $0 }
        self.serviceStream = stream

        self.serviceClient = serviceClient
        self.serviceInformer = ServiceInformer(
            serviceClient: serviceClient,
            logger: logger,
            eventContinuation: continuation
        )
    }

    // MARK: - Public API

    /// 制御ループを起動する。Task がキャンセルされるまで実行し続ける。
    ///
    /// C1(結線)担当は以下のように呼ぶ:
    /// ```swift
    /// Task { await serviceStatusReconciler.run() }
    /// ```
    public func run() async {
        logger.info("ServiceStatusReconciler: starting")

        await withTaskGroup(of: Void.self) { group in
            // 子タスク 1: ServiceInformer の list+watch ループ
            group.addTask { [self] in
                await serviceInformer.run()
            }
            // 子タスク 2: イベント駆動 reconcile ループ
            group.addTask { [self] in
                await eventLoop()
            }
        }

        logger.info("ServiceStatusReconciler: stopped")
    }

    // MARK: - Private: イベントループ

    private func eventLoop() async {
        for await event in serviceStream {
            if Task.isCancelled { break }
            await handleEvent(event)
        }
    }

    private func handleEvent(_ event: ServiceWatchEvent) async {
        switch event {
        case .added(let svc):
            await reconcileAdded(svc)
        case .modified(let svc):
            await reconcileModified(svc)
        case .deleted(let svc):
            await reconcileDeleted(svc)
        }
    }

    // MARK: - Private: 個別 reconcile

    /// Service 追加: type=LoadBalancer で status 未設定なら VIP を採番・書き戻す。
    private func reconcileAdded(_ svc: core.v1.Service) async {
        guard isLoadBalancer(svc) else { return }
        guard let uid = svc.metadata?.uid else { return }

        // 既に自分が採番済みならスキップ (relist 後の重複 added に対する冪等)
        if uidToVIP[uid] != nil { return }

        // status 設定済み (他のコントローラが先に書いた場合) もスキップ
        if let existing = existingVIP(svc) {
            // 採番済みとして記録しておく (解放追跡のため)
            uidToVIP[uid] = existing
            logger.debug("ServiceStatusReconciler: VIP 設定済みを検知、追跡登録",
                         metadata: [
                             "namespace": .string(svc.metadata?.namespace ?? ""),
                             "name": .string(svc.metadata?.name ?? ""),
                             "vip": .string(existing),
                         ])
            return
        }

        await allocateAndPatch(svc)
    }

    /// Service 更新: type=LoadBalancer に変わった場合や status が消えた場合を再処理。
    private func reconcileModified(_ svc: core.v1.Service) async {
        guard let uid = svc.metadata?.uid else { return }

        if !isLoadBalancer(svc) {
            // LoadBalancer でなくなった場合は採番済み VIP を解放
            if let vip = uidToVIP.removeValue(forKey: uid) {
                vipAllocator.release(vip)
                logger.info("ServiceStatusReconciler: type 変更で VIP 解放",
                            metadata: [
                                "uid": .string(uid),
                                "vip": .string(vip),
                            ])
                // VIP 解放後: gateway へ変化を通知する
                await notifyVIPsChanged()
            }
            return
        }

        // 採番済みの場合は status が保持されているか確認する
        if let vip = uidToVIP[uid] {
            // status に VIP が設定されていれば冪等スキップ
            if let current = existingVIP(svc), current == vip { return }
            // status が消えていたら再書き込み
            logger.info("ServiceStatusReconciler: status が消えたため再 PATCH",
                        metadata: [
                            "namespace": .string(svc.metadata?.namespace ?? ""),
                            "name": .string(svc.metadata?.name ?? ""),
                            "vip": .string(vip),
                        ])
            await patchStatus(svc: svc, vip: vip)
            // VIP 集合は不変だが gateway の収束を担保するため冪等に通知する (M3)
            await notifyVIPsChanged()
            return
        }

        // 未採番 (LoadBalancer に変わったタイミング) → 採番・書き戻し
        if existingVIP(svc) == nil {
            await allocateAndPatch(svc)
        } else if let existing = existingVIP(svc) {
            uidToVIP[uid] = existing
        }
    }

    /// Service 削除: 採番済み VIP を解放する。
    private func reconcileDeleted(_ svc: core.v1.Service) async {
        guard let uid = svc.metadata?.uid else { return }
        if let vip = uidToVIP.removeValue(forKey: uid) {
            vipAllocator.release(vip)
            logger.info("ServiceStatusReconciler: VIP 解放",
                        metadata: [
                            "namespace": .string(svc.metadata?.namespace ?? ""),
                            "name": .string(svc.metadata?.name ?? ""),
                            "uid": .string(uid),
                            "vip": .string(vip),
                        ])
            // VIP 解放後: gateway へ VIP セットの変化を通知する
            // unstructured Task を廃止し、構造化並行性の中で直接 await する
            await notifyVIPsChanged()
        }
    }

    // MARK: - Private: VIP 採番 + status PATCH

    private func allocateAndPatch(_ svc: core.v1.Service) async {
        guard let uid = svc.metadata?.uid else { return }
        let ns = svc.metadata?.namespace ?? "default"
        let name = svc.metadata?.name ?? ""

        guard let vip = vipAllocator.allocate() else {
            logger.error("ServiceStatusReconciler: VIP プールが枯渇",
                         metadata: ["namespace": .string(ns), "name": .string(name)])
            return
        }

        logger.info("ServiceStatusReconciler: VIP 採番",
                    metadata: [
                        "namespace": .string(ns),
                        "name": .string(name),
                        "vip": .string(vip),
                    ])

        uidToVIP[uid] = vip

        await patchStatus(svc: svc, vip: vip)

        // VIP 採番後: gateway へ VIP セットの変化を通知する
        await notifyVIPsChanged()
    }

    /// status.loadBalancer.ingress を PATCH する。
    /// NodeController パターン: GET で resourceVersion を取得し、PATCH。409 なら最大 5 回リトライ。
    private func patchStatus(svc: core.v1.Service, vip: String) async {
        let ns = svc.metadata?.namespace ?? "default"
        let name = svc.metadata?.name ?? ""
        let uid = svc.metadata?.uid ?? ""

        let getPath    = "/api/v1/namespaces/\(ns)/services/\(name)"
        let patchPath  = "/api/v1/namespaces/\(ns)/services/\(name)/status"

        for attempt in 1...Self.maxRetries {
            do {
                // GET で最新 resourceVersion を取得する
                let getResp = try await rawRestClient.get(path: getPath)
                guard (200..<300).contains(getResp.statusCode),
                      let body = getResp.body,
                      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let meta = json["metadata"] as? [String: Any],
                      let rv = meta["resourceVersion"] as? String
                else {
                    logger.warning("ServiceStatusReconciler: GET resourceVersion 取得失敗",
                                   metadata: [
                                       "namespace": .string(ns),
                                       "name": .string(name),
                                       "attempt": .stringConvertible(attempt),
                                   ])
                    // リトライしない (Service が消えた可能性)
                    // 採番済み VIP を解放し、gateway へ VIP セットの変化を通知する
                    vipAllocator.release(vip)
                    uidToVIP.removeValue(forKey: uid)
                    await notifyVIPsChanged()
                    return
                }

                // PATCH ボディを構築する
                // content-type: application/strategic-merge-patch+json
                let patchBody: [String: Any] = [
                    "metadata": ["resourceVersion": rv],
                    "status": [
                        "loadBalancer": [
                            "ingress": [["ip": vip]]
                        ]
                    ]
                ]
                let patchData = try JSONSerialization.data(withJSONObject: patchBody)

                let patchResp = try await rawRestClient.patch(
                    path: patchPath,
                    body: patchData,
                    headers: [("Content-Type", "application/strategic-merge-patch+json")]
                )

                if patchResp.statusCode == 409 {
                    // Conflict: 次の試行で再 GET する
                    logger.debug("ServiceStatusReconciler: PATCH 409 Conflict、リトライ",
                                 metadata: [
                                     "namespace": .string(ns),
                                     "name": .string(name),
                                     "attempt": .stringConvertible(attempt),
                                 ])
                    if attempt < Self.maxRetries { continue }
                    logger.error("ServiceStatusReconciler: PATCH リトライ上限超過",
                                 metadata: ["namespace": .string(ns), "name": .string(name)])
                    // 採番したが永続化できなかったので VIP を解放し、gateway へ変化を通知する
                    vipAllocator.release(vip)
                    uidToVIP.removeValue(forKey: uid)
                    await notifyVIPsChanged()
                    return
                }

                guard (200..<300).contains(patchResp.statusCode) else {
                    let bodyStr = patchResp.body.flatMap { String(data: $0, encoding: .utf8) } ?? "(empty)"
                    logger.error("ServiceStatusReconciler: PATCH 失敗",
                                 metadata: [
                                     "namespace": .string(ns),
                                     "name": .string(name),
                                     "statusCode": .stringConvertible(patchResp.statusCode),
                                     "body": .string(bodyStr),
                                 ])
                    return
                }

                logger.info("ServiceStatusReconciler: status.loadBalancer.ingress を書き戻し完了",
                            metadata: [
                                "namespace": .string(ns),
                                "name": .string(name),
                                "vip": .string(vip),
                                "attempt": .stringConvertible(attempt),
                            ])
                return

            } catch {
                logger.error("ServiceStatusReconciler: PATCH 中にエラー",
                             metadata: [
                                 "namespace": .string(ns),
                                 "name": .string(name),
                                 "attempt": .stringConvertible(attempt),
                                 "error": .string("\(error)"),
                             ])
                return
            }
        }
    }

    // MARK: - Private: ヘルパ

    /// Service の type が LoadBalancer かどうか判定する。
    private func isLoadBalancer(_ svc: core.v1.Service) -> Bool {
        svc.spec?.type == "LoadBalancer"
    }

    /// status.loadBalancer.ingress の先頭 IP を返す。設定されていなければ nil。
    private func existingVIP(_ svc: core.v1.Service) -> String? {
        svc.status?.loadBalancer?.ingress?.first?.ip
    }

    // MARK: - Private: VIP 変化通知

    /// 現在の全 VIP リストを onVIPsChanged コールバックに渡す。
    /// VIP 採番 / 解放後に呼ぶこと (actor 隔離内での呼び出しなのでコピーは安全)。
    private func notifyVIPsChanged() async {
        guard let callback = onVIPsChanged else { return }
        let currentVIPs = Array(uidToVIP.values)
        await callback(currentVIPs)
    }
}
