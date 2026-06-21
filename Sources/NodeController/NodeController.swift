import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - K8sNodeClient

/// SwiftkubeClient の Node 操作を抽象化するプロトコル。
/// テスト用の FakeNodeClient と実 KubernetesClient の両方に適用する。
///
/// NodeStatus の更新は SwiftkubeModel が declaredFeatures を持たないため
/// RawRestClient 経由の raw JSON PUT で行う。このプロトコルには含まない。
public protocol K8sNodeClient: Sendable {
    func getNode(name: String) async throws -> core.v1.Node
    func createNode(_ node: core.v1.Node) async throws -> core.v1.Node
}

// MARK: - K8sLeaseClient

/// SwiftkubeClient の Lease 操作を抽象化するプロトコル。
public protocol K8sLeaseClient: Sendable {
    func getLease(namespace: String, name: String) async throws -> coordination.v1.Lease
    func createLease(namespace: String, _ lease: coordination.v1.Lease) async throws -> coordination.v1.Lease
    func updateLease(namespace: String, _ lease: coordination.v1.Lease) async throws -> coordination.v1.Lease
}

// MARK: - KubernetesClient adapters

extension KubernetesClient: K8sNodeClient {
    public func getNode(name: String) async throws -> core.v1.Node {
        try await nodes.get(name: name)
    }

    public func createNode(_ node: core.v1.Node) async throws -> core.v1.Node {
        try await nodes.create(node)
    }
}

extension KubernetesClient: K8sLeaseClient {
    public func getLease(namespace: String, name: String) async throws -> coordination.v1.Lease {
        try await coordinationV1.leases.get(in: .namespace(namespace), name: name)
    }

    public func createLease(namespace: String, _ lease: coordination.v1.Lease) async throws -> coordination.v1.Lease {
        try await coordinationV1.leases.create(inNamespace: .namespace(namespace), lease)
    }

    public func updateLease(namespace: String, _ lease: coordination.v1.Lease) async throws -> coordination.v1.Lease {
        try await coordinationV1.leases.update(inNamespace: .namespace(namespace), lease)
    }
}

// MARK: - NodeController

/// Kubernetes Node の登録・NodeStatus 更新・Lease 管理を行うコントローラ。
///
/// 責務:
/// - 起動時に Node を作成または再利用する
/// - NodeStatus を PUT (+ conflict リトライ) で更新する
/// - kube-node-lease namespace の Lease を 10s 間隔で renew する
/// - graceful shutdown で NotReady 状態に遷移する
public actor NodeController {
    private let config: KanataConfig
    private let nodeClient: any K8sNodeClient
    private let leaseClient: any K8sLeaseClient
    private let rawRestClient: any RawRestClient
    private let logger: Logger

    /// ノードが control-plane ロールかどうか。
    /// true のとき `node-role.kubernetes.io/control-plane: ""` ラベルを付与する。
    /// ADR-0023 D-1/D-3: worker ノードは false。
    private let isControlPlane: Bool

    /// control-plane taint (`node-role.kubernetes.io/control-plane:NoSchedule`) を
    /// Node に付与するか。kind 準拠: worker が存在するクラスタの control-plane ノードでのみ true。
    /// single-node(CP のみ)クラスタでは false にし、kind 同様 taint を外すことで
    /// toleration を持たない通常 pod も CP ノードへスケジュール可能にする。
    /// worker ノードには元々 taint を付けない(通常 pod がそのまま乗る)。
    private let applyControlPlaneTaint: Bool

    /// Lease の namespace (Kubernetes 規約固定)
    private let leaseNamespace = "kube-node-lease"
    /// Lease を renew する間隔
    private let leaseRenewInterval: Duration = .seconds(10)
    /// Lease duration (これを超えると node controller manager が NotReady 判定)
    private let leaseDurationSeconds: Int32 = 40

    /// 本番用イニシャライザ。rawRestClient は必須。
    ///
    /// - Parameters:
    ///   - isControlPlane: `true` のとき `node-role.kubernetes.io/control-plane: ""`
    ///     ラベルを Node に付与する (ADR-0023 D-3)。デフォルトは `false`(後方互換)。
    public init(
        config: KanataConfig,
        nodeClient: any K8sNodeClient,
        leaseClient: any K8sLeaseClient,
        rawRestClient: any RawRestClient,
        logger: Logger,
        isControlPlane: Bool = false,
        applyControlPlaneTaint: Bool = false
    ) {
        self.config = config
        self.nodeClient = nodeClient
        self.leaseClient = leaseClient
        self.rawRestClient = rawRestClient
        // Logger に nodeName を付与してノード間のログを分離する (ADR-0023 D-4)。
        var nodeLogger = logger
        nodeLogger[metadataKey: "node"] = .string(config.nodeName)
        self.logger = nodeLogger
        self.isControlPlane = isControlPlane
        self.applyControlPlaneTaint = applyControlPlaneTaint
    }

    // MARK: - Public API

    /// コントローラを起動する。Node 登録・NodeStatus 初期更新・Lease 管理ループを開始する。
    /// タスクキャンセルで graceful shutdown する。
    ///
    /// static pod モード(config.staticPodPath が non-nil)では apiserver 不在を許容する。
    /// これは自前 CP の鶏卵問題に対応するため:
    ///   kanata が起こす apiserver の静的 Pod が立つ前に NodeController が死なないよう、
    ///   ensureNode/updateNodeStatus/ensureLease をリトライループで囲む。
    /// 通常モード(staticPodPath=nil)では従来どおり即 throw(回帰防止)。
    public func start() async throws {
        logger.info("NodeController starting", metadata: ["node": .string(config.nodeName)])

        // kanata は常に同一プロセス内で CP(apiserver/etcd 静的 pod)を起動するため、
        // worker ノードを含む全 NodeController が apiserver 就緒まで待機する必要がある。
        let tolerant = true

        let node: core.v1.Node
        if tolerant {
            node = try await retryUntilSucceeds(label: "ensureNode") { [self] in
                try await self.ensureNode()
            }
        } else {
            node = try await ensureNode()
        }
        logger.info("Node ensured", metadata: [
            "node": .string(config.nodeName),
            "resourceVersion": .string(node.metadata?.resourceVersion ?? "?"),
        ])

        // NodeStatus raw PUT: declaredFeatures を常にマージするため SwiftkubeClient は使わない。
        if tolerant {
            try await retryUntilSucceeds(label: "updateNodeStatus") { [self] in
                try await self.updateNodeStatus()
            }
            try await retryUntilSucceeds(label: "ensureLease") { [self] in
                try await self.ensureLease()
            }
        } else {
            try await updateNodeStatus()
            try await ensureLease()
        }

        logger.info("NodeController ready", metadata: ["node": .string(config.nodeName)])

        try await runLeaseRenewLoop()
    }

    /// apiserver が応答するまでリトライし続けるヘルパー。
    /// タスクキャンセルで即抜ける。リトライ間隔は 5s。
    /// CP boot は数分かかるためタイムアウトは設けない。
    @discardableResult
    private func retryUntilSucceeds<T: Sendable>(
        label: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let retryInterval: Duration = .seconds(5)
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                attempt += 1
                if Task.isCancelled { throw error }
                logger.warning(
                    "NodeController: \(label) failed, retrying (apiserver may not be ready yet)",
                    metadata: [
                        "attempt": .stringConvertible(attempt),
                        "error": .string("\(error)"),
                    ]
                )
                try await Task.sleep(for: retryInterval)
            }
        }
    }

    /// graceful shutdown: NotReady condition を PUT して終了する。
    public func shutdown() async {
        logger.info("NodeController shutdown: setting NotReady", metadata: ["node": .string(config.nodeName)])
        do {
            try await setNodeNotReady()
        } catch {
            logger.warning("Failed to set NotReady on shutdown", metadata: ["error": .string("\(error)")])
        }
    }

    // MARK: - Node registration

    /// Node が存在しなければ作成し、存在すれば既存を返す。
    /// Node 作成は rawRestClient 経由の raw JSON POST で行う。
    /// SwiftkubeClient の encode では metadata.labels が落ちることがあるため。
    func ensureNode() async throws -> core.v1.Node {
        do {
            let existing = try await nodeClient.getNode(name: config.nodeName)
            logger.debug("Existing node found", metadata: ["node": .string(config.nodeName)])
            return existing
        } catch {
            guard isNotFound(error) else { throw error }
            logger.info("Node not found; creating", metadata: ["node": .string(config.nodeName)])
            let body = try buildNodeCreateBody()
            let resp = try await rawRestClient.post(path: "/api/v1/nodes", body: body)
            guard (200..<300).contains(resp.statusCode) else {
                let bodyStr = resp.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                logger.error("Node create failed", metadata: ["statusCode": .stringConvertible(resp.statusCode), "body": .string(bodyStr)])
                throw NodeControllerError.nodeStatusPutFailed(statusCode: resp.statusCode)
            }
            return try await nodeClient.getNode(name: config.nodeName)
        }
    }

    /// Node 作成用 raw JSON ボディを組み立てる。
    /// labels / taint / spec を含む完全な Node オブジェクトを送る。
    ///
    /// control-plane ノード (`isControlPlane=true`) の場合は
    /// `node-role.kubernetes.io/control-plane: ""` ラベルを追加する (ADR-0023 D-3)。
    /// taint は `applyControlPlaneTaint` のときだけ付与する(下記参照)。
    /// `internal`(`private` から緩和): @testable import で create body の taint を直接検証するため。
    func buildNodeCreateBody() throws -> Data {
        var labels: [String: String] = [
            "kubernetes.io/os": "linux",
            "kubernetes.io/arch": "arm64",
            "type": "virtual-kubelet",
        ]
        if isControlPlane {
            // control-plane ロールラベル。空文字が Kubernetes の慣例。
            labels["node-role.kubernetes.io/control-plane"] = ""
        }
        // taint 方針 (kind/kubeadm 準拠、ADR-0023):
        //   - worker ノード: taint なし → toleration を持たない通常 pod がそのまま乗る。
        //   - control-plane ノード: worker が存在するクラスタでのみ
        //     node-role.kubernetes.io/control-plane:NoSchedule を付与する。
        //     single-node(CP のみ)クラスタでは kind 同様 taint を外し、
        //     通常 pod も CP ノードへスケジュール可能にする(applyControlPlaneTaint で制御)。
        // 旧実装は全ノードに virtual-kubelet.io/provider:NoSchedule を無条件付与しており、
        // 純 kanata クラスタ(M24)で通常 pod が一切スケジュールできない不具合があった。
        var taints: [[String: String]] = []
        if applyControlPlaneTaint {
            taints.append([
                "effect": "NoSchedule",
                "key": "node-role.kubernetes.io/control-plane",
            ])
        }
        let body: [String: Any] = [
            "apiVersion": "v1",
            "kind": "Node",
            "metadata": [
                "name": config.nodeName,
                "labels": labels,
            ] as [String: Any],
            "spec": [
                "taints": taints,
            ] as [String: Any],
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    // MARK: - NodeStatus update (raw JSON PUT + conflict retry)
    //
    // SwiftkubeModel は declaredFeatures フィールドを持たないため、
    // NodeStatus の PUT は常に RawRestClient 経由で行う。
    // declaredFeatures を毎回マージすることで、PUT による上書き消去を防ぐ。

    /// NodeStatus を raw JSON PUT で更新する。409 Conflict が返ったら GET → PUT をリトライする。
    /// `declaredFeatures: ["ExtendWebSocketsToKubelet"]` を常にマージして送る。
    public func updateNodeStatus(ready: Bool = true) async throws {
        let path = "/api/v1/nodes/\(config.nodeName)/status"
        let maxRetries = 5
        for attempt in 1...maxRetries {
            do {
                let current = try await nodeClient.getNode(name: config.nodeName)
                guard let rv = current.metadata?.resourceVersion else {
                    throw NodeControllerError.missingResourceVersion
                }
                let body = try buildNodeStatusBody(ready: ready, node: current, resourceVersion: rv)
                let resp = try await rawRestClient.put(path: path, body: body)
                if resp.statusCode == 409 {
                    logger.debug("NodeStatus conflict; retrying", metadata: ["attempt": .stringConvertible(attempt)])
                    if attempt < maxRetries { continue }
                    throw NodeControllerError.nodeStatusPutFailed(statusCode: 409)
                }
                guard (200..<300).contains(resp.statusCode) else {
                    let bodyStr = resp.body.flatMap { String(data: $0, encoding: .utf8) } ?? "(empty)"
                    logger.error("NodeStatus PUT failed", metadata: [
                        "node": .string(config.nodeName),
                        "statusCode": .stringConvertible(resp.statusCode),
                        "attempt": .stringConvertible(attempt),
                        "body": .string(bodyStr),
                    ])
                    throw NodeControllerError.nodeStatusPutFailed(statusCode: resp.statusCode)
                }
                logger.debug("NodeStatus updated", metadata: ["node": .string(config.nodeName), "attempt": .stringConvertible(attempt)])
                return
            } catch let err as NodeControllerError {
                throw err
            } catch {
                guard isConflict(error), attempt < maxRetries else {
                    logger.error("NodeStatus update failed", metadata: ["node": .string(config.nodeName), "attempt": .stringConvertible(attempt), "error": .string("\(error)")])
                    throw error
                }
                logger.debug("NodeStatus conflict (swiftkube); retrying", metadata: ["attempt": .stringConvertible(attempt)])
            }
        }
    }

    /// graceful shutdown 用: NotReady condition を raw JSON PUT で設定する。
    private func setNodeNotReady() async throws {
        try await updateNodeStatus(ready: false)
    }

    /// NodeStatus を組み立てる。
    private func buildNodeStatus(ready: Bool) -> core.v1.NodeStatus {
        let totalCPUs = ProcessInfo.processInfo.activeProcessorCount
        let allocatableCPUs = max(1, totalCPUs - config.reservedCPUs)

        let totalMemBytes = totalPhysicalMemoryBytes()
        let allocatableMemBytes = max(0, totalMemBytes - config.reservedMemoryBytes)

        let ip = primaryIPv4Address() ?? "127.0.0.1"
        let hostname = config.nodeName
        let now = Date()

        let readyStatus = ready ? "True" : "False"
        let readyReason = ready ? "KanataReady" : "KanataShutdown"
        let readyMessage = ready ? "kanata node is running" : "kanata node is shutting down"

        let addresses: [core.v1.NodeAddress] = [
            core.v1.NodeAddress(address: ip, type: "InternalIP"),
            core.v1.NodeAddress(address: hostname, type: "Hostname"),
        ]
        let allocatable: [String: Quantity] = [
            "cpu": Quantity(integerLiteral: allocatableCPUs),
            "memory": Quantity("\(allocatableMemBytes / 1024)Ki") ?? Quantity(integerLiteral: 0),
            "pods": Quantity(integerLiteral: 110),
        ]
        let capacity: [String: Quantity] = [
            "cpu": Quantity(integerLiteral: totalCPUs),
            "memory": Quantity("\(totalMemBytes / 1024)Ki") ?? Quantity(integerLiteral: 0),
            "pods": Quantity(integerLiteral: 110),
        ]
        let conditions: [core.v1.NodeCondition] = [
            core.v1.NodeCondition(
                lastHeartbeatTime: now,
                lastTransitionTime: now,
                message: "kanata has sufficient memory",
                reason: "KubeletHasSufficientMemory",
                status: "False",
                type: "MemoryPressure"
            ),
            core.v1.NodeCondition(
                lastHeartbeatTime: now,
                lastTransitionTime: now,
                message: "kanata has no disk pressure",
                reason: "KubeletHasNoDiskPressure",
                status: "False",
                type: "DiskPressure"
            ),
            core.v1.NodeCondition(
                lastHeartbeatTime: now,
                lastTransitionTime: now,
                message: "kanata has sufficient PID available",
                reason: "KubeletHasSufficientPID",
                status: "False",
                type: "PIDPressure"
            ),
            core.v1.NodeCondition(
                lastHeartbeatTime: now,
                lastTransitionTime: now,
                message: "kanata node network is ready",
                reason: "RouteCreated",
                status: "False",
                type: "NetworkUnavailable"
            ),
            core.v1.NodeCondition(
                lastHeartbeatTime: now,
                lastTransitionTime: now,
                message: readyMessage,
                reason: readyReason,
                status: readyStatus,
                type: "Ready"
            ),
        ]
        return core.v1.NodeStatus(
            addresses: addresses,
            allocatable: allocatable,
            capacity: capacity,
            conditions: conditions,
            daemonEndpoints: core.v1.NodeDaemonEndpoints(
                kubeletEndpoint: core.v1.DaemonEndpoint(Port: Int32(config.kubeletPort))
            ),
            nodeInfo: core.v1.NodeSystemInfo(
                architecture: "arm64",
                bootID: bootID(),
                containerRuntimeVersion: "kanata://\(kanataVersion)",
                kernelVersion: kernelVersionString(),
                kubeProxyVersion: "",
                kubeletVersion: kanataVersion,
                machineID: machineID(),
                operatingSystem: "linux",
                osImage: "macOS/Apple Silicon (virtual-kubelet)",
                systemUUID: systemUUID()
            )
        )
    }

    /// NodeStatus の raw JSON ボディを組み立てる。
    /// `declaredFeatures: ["ExtendWebSocketsToKubelet"]` を常にマージする。
    /// SwiftkubeModel がエンコードした既存フィールド(addresses/capacity 等)も保持する。
    func buildNodeStatusBody(ready: Bool, node: core.v1.Node, resourceVersion: String) throws -> Data {
        // SwiftkubeModel でビルドした NodeStatus をベースにする。
        // これにより capacity / allocatable / addresses / nodeInfo 等が含まれる。
        let newStatus = buildNodeStatus(ready: ready)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let statusData = try encoder.encode(newStatus)
        var statusDict = (try JSONSerialization.jsonObject(with: statusData) as? [String: Any]) ?? [:]

        // declaredFeatures を常にマージ(上書きではなく確保)
        statusDict["declaredFeatures"] = ["ExtendWebSocketsToKubelet"]

        // allocatable を明示的に組み立てる。
        // SwiftkubeModel の Quantity エンコード + JSONSerialization 往復で
        // pods エントリが欠落する場合があるため、直接辞書で設定する。
        let totalCPUs = ProcessInfo.processInfo.activeProcessorCount
        let allocatableCPUs = max(1, totalCPUs - config.reservedCPUs)
        let totalMemBytes = totalPhysicalMemoryBytes()
        let allocatableMemBytes = max(0, totalMemBytes - config.reservedMemoryBytes)
        statusDict["allocatable"] = [
            "cpu": "\(allocatableCPUs)",
            "memory": "\(allocatableMemBytes / 1024)Ki",
            "pods": "110",
        ] as [String: String]

        // /status サブリソースへの PUT でも metadata.labels は body の内容で
        // 上書きされるため、labels を明示的に含める。
        var metadata: [String: Any] = [
            "name": config.nodeName,
            "resourceVersion": resourceVersion,
        ]
        if var labels = node.metadata?.labels, !labels.isEmpty {
            // 既存 Node の labels を引き継ぎつつ、control-plane ラベルが欠落していれば補完する。
            if isControlPlane {
                labels["node-role.kubernetes.io/control-plane"] = ""
            }
            metadata["labels"] = labels as [String: String]
        } else {
            // Node に labels がない場合でも kanata の既定 labels を付与する (ADR-0023 D-3)。
            var defaultLabels: [String: String] = [
                "kubernetes.io/os": "linux",
                "kubernetes.io/arch": "arm64",
                "type": "virtual-kubelet",
            ]
            if isControlPlane {
                defaultLabels["node-role.kubernetes.io/control-plane"] = ""
            }
            metadata["labels"] = defaultLabels
        }

        // NodeRestriction 有効時、spec.taints を body に含めないと
        // NodeRestriction が「taint 削除」と解釈して 403 を返す。
        // fetch した node の taints を verbatim で含める(auto 管理の
        // node.kubernetes.io/not-ready 等も含めて全部を写す)。
        var spec: [String: Any] = [:]
        if let taints = node.spec?.taints, !taints.isEmpty {
            let taintsData = try encoder.encode(taints)
            if let taintsArray = try JSONSerialization.jsonObject(with: taintsData) as? [[String: Any]] {
                spec["taints"] = taintsArray
            }
        }

        var body: [String: Any] = [
            "apiVersion": "v1",
            "kind": "Node",
            "metadata": metadata,
            "status": statusDict,
        ]
        if !spec.isEmpty {
            body["spec"] = spec
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    // MARK: - Lease management

    /// Lease が存在しなければ raw JSON POST で作成する。
    /// SwiftkubeClient の `createLease` は MicroTime フォーマット (`2006-01-02T15:04:05.000000Z`) を
    /// 送れない(`.iso8601` → `Z` 末尾のみ)ため、raw REST で POST する。
    func ensureLease() async throws {
        // GET: resourceVersion 取得に SwiftkubeClient を使う(decode は問題ない)
        do {
            _ = try await leaseClient.getLease(namespace: leaseNamespace, name: config.nodeName)
            logger.debug("Existing lease found")
            return
        } catch {
            guard isNotFound(error) else { throw error }
        }

        logger.info("Lease not found; creating", metadata: ["node": .string(config.nodeName)])
        let now = Date()
        let body = try buildLeaseBody(resourceVersion: nil, acquireTime: now, renewTime: now)
        let path = "/apis/coordination.k8s.io/v1/namespaces/\(leaseNamespace)/leases"
        let resp = try await rawRestClient.post(path: path, body: body)
        guard (200..<300).contains(resp.statusCode) else {
            let bodyStr = resp.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            logger.error("Lease create failed", metadata: ["statusCode": .stringConvertible(resp.statusCode), "body": .string(bodyStr)])
            throw NodeControllerError.leaseOperationFailed(statusCode: resp.statusCode)
        }
    }

    /// Lease を renew し続けるループ。タスクキャンセルで終了する。
    private func runLeaseRenewLoop() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: leaseRenewInterval)
            guard !Task.isCancelled else { break }
            do {
                try await renewLease()
            } catch {
                logger.warning("Lease renew failed", metadata: ["error": .string("\(error)")])
            }
        }
    }

    /// Lease の renewTime を現在時刻に更新する (raw JSON PUT + conflict retry)。
    func renewLease() async throws {
        let maxRetries = 3
        let path = "/apis/coordination.k8s.io/v1/namespaces/\(leaseNamespace)/leases/\(config.nodeName)"
        for attempt in 1...maxRetries {
            // GET で現在の resourceVersion を取得する
            let existing = try await leaseClient.getLease(namespace: leaseNamespace, name: config.nodeName)
            guard let rv = existing.metadata?.resourceVersion else {
                throw NodeControllerError.missingResourceVersion
            }
            let now = Date()
            let acquireTime = existing.spec?.acquireTime ?? now
            let body = try buildLeaseBody(resourceVersion: rv, acquireTime: acquireTime, renewTime: now)
            let resp = try await rawRestClient.put(path: path, body: body)
            if resp.statusCode == 409 {
                logger.debug("Lease conflict; retrying", metadata: ["attempt": .stringConvertible(attempt)])
                if attempt < maxRetries { continue }
                throw NodeControllerError.leaseOperationFailed(statusCode: 409)
            }
            guard (200..<300).contains(resp.statusCode) else {
                throw NodeControllerError.leaseOperationFailed(statusCode: resp.statusCode)
            }
            logger.debug("Lease renewed")
            return
        }
    }

    /// MicroTime フォーマット文字列を生成する。
    /// Kubernetes が要求する形式: `2006-01-02T15:04:05.000000Z`
    private func microTimeString(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let micros = (c.nanosecond ?? 0) / 1000
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",
            c.year ?? 0, c.month ?? 0, c.day ?? 0,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0,
            micros
        )
    }

    /// Lease の raw JSON ボディを組み立てる。
    private func buildLeaseBody(resourceVersion: String?, acquireTime: Date, renewTime: Date) throws -> Data {
        var metadata: [String: Any] = [
            "name": config.nodeName,
            "namespace": leaseNamespace,
        ]
        if let rv = resourceVersion {
            metadata["resourceVersion"] = rv
        }
        let body: [String: Any] = [
            "apiVersion": "coordination.k8s.io/v1",
            "kind": "Lease",
            "metadata": metadata,
            "spec": [
                "acquireTime": microTimeString(acquireTime),
                "holderIdentity": config.nodeName,
                "leaseDurationSeconds": Int(leaseDurationSeconds),
                "renewTime": microTimeString(renewTime),
            ] as [String: Any],
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    // MARK: - Error helpers

    private func isNotFound(_ error: Error) -> Bool {
        guard case .statusError(let status) = error as? SwiftkubeClientError else { return false }
        return status.code == 404
    }

    private func isConflict(_ error: Error) -> Bool {
        guard case .statusError(let status) = error as? SwiftkubeClientError else { return false }
        return status.code == 409
    }

    // MARK: - System info helpers

    private func totalPhysicalMemoryBytes() -> Int64 {
        Int64(ProcessInfo.processInfo.physicalMemory)
    }

    private func bootID() -> String {
        // macOS には /proc/sys/kernel/random/boot_id がない。
        // カーネルブート UUID の代替として kern.bootsessionuuid を使う。
        var name = [CTL_KERN, 58]  // 58 = KERN_BOOTSESSIONUUID (macOS specific)
        var buf = [UInt8](repeating: 0, count: 64)
        var size = buf.count
        let ret = sysctl(&name, 2, &buf, &size, nil, 0)
        if ret == 0 && size > 1 {
            return String(decoding: buf.prefix(size - 1), as: UTF8.self)
        }
        return UUID().uuidString.lowercased()
    }

    private func kernelVersionString() -> String {
        var utsname = utsname()
        uname(&utsname)
        return withUnsafeBytes(of: &utsname.release) { rawPtr in
            let ptr = rawPtr.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let len = rawPtr.count
            let slice = UnsafeBufferPointer(start: ptr, count: len)
            let end = slice.firstIndex(of: 0) ?? len
            return String(decoding: slice.prefix(end), as: UTF8.self)
        }
    }

    private func machineID() -> String {
        // IOPlatformUUID として Hardware UUID を使う (man sysctl に相当する固定値)
        var name = [CTL_KERN, KERN_HOSTNAME]
        var buf = [UInt8](repeating: 0, count: 256)
        var size = buf.count
        sysctl(&name, 2, &buf, &size, nil, 0)
        // hostname を seed にした deterministic UUID でも可だが、ここは IOKit が使えない環境向けに hostname ベースにする
        let hostnameStr = String(decoding: buf.prefix(size - 1), as: UTF8.self)
        return UUID(uuidString: hostnameStr)?.uuidString ?? UUID().uuidString
    }

    private func systemUUID() -> String {
        machineID()
    }
}

// MARK: - NodeControllerError

public enum NodeControllerError: Error, CustomStringConvertible {
    case missingResourceVersion
    case nodeStatusPutFailed(statusCode: Int)
    case leaseOperationFailed(statusCode: Int)

    public var description: String {
        switch self {
        case .missingResourceVersion:
            return "Node is missing metadata.resourceVersion"
        case .nodeStatusPutFailed(let code):
            return "NodeStatus PUT failed with HTTP \(code)"
        case .leaseOperationFailed(let code):
            return "Lease operation failed with HTTP \(code)"
        }
    }
}
