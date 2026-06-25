import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - K8sNodeClient

/// Protocol abstracting Node operations for SwiftkubeClient.
/// Applied to both the test FakeNodeClient and the real KubernetesClient.
///
/// NodeStatus updates are performed via RawRestClient as raw JSON PUT because
/// SwiftkubeModel does not have a declaredFeatures field. Not included in this protocol.
public protocol K8sNodeClient: Sendable {
    func getNode(name: String) async throws -> core.v1.Node
    func createNode(_ node: core.v1.Node) async throws -> core.v1.Node
}

// MARK: - K8sLeaseClient

/// Protocol abstracting Lease operations for SwiftkubeClient.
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

/// Controller that handles Kubernetes Node registration, NodeStatus updates, and Lease management.
///
/// Responsibilities:
/// - Create or reuse a Node at startup
/// - Update NodeStatus via PUT (with conflict retry)
/// - Renew the Lease in the kube-node-lease namespace every 10s
/// - Transition to NotReady on graceful shutdown
public actor NodeController {
    private let config: KanataConfig
    private let nodeClient: any K8sNodeClient
    private let leaseClient: any K8sLeaseClient
    private let rawRestClient: any RawRestClient
    private let logger: Logger

    /// Whether the node has the control-plane role.
    /// When true, adds the `node-role.kubernetes.io/control-plane: ""` label.
    /// ADR-0023 D-1/D-3: worker nodes are false.
    private let isControlPlane: Bool

    /// Whether to apply the control-plane taint
    /// (`node-role.kubernetes.io/control-plane:NoSchedule`) to the Node.
    /// kind-compatible: only true for control-plane nodes in clusters that have workers.
    /// In a single-node (CP-only) cluster, set to false to omit the taint (same as kind),
    /// allowing normal pods without tolerations to schedule on the CP node.
    /// Worker nodes never receive this taint (normal pods run on them as-is).
    private let applyControlPlaneTaint: Bool

    /// Lease namespace (fixed by Kubernetes convention)
    private let leaseNamespace = "kube-node-lease"
    /// Interval at which the Lease is renewed
    private let leaseRenewInterval: Duration = .seconds(10)
    /// Lease duration (if exceeded, the node controller manager marks the node NotReady)
    private let leaseDurationSeconds: Int32 = 40

    /// Production initializer. rawRestClient is required.
    ///
    /// - Parameters:
    ///   - isControlPlane: When `true`, adds the
    ///     `node-role.kubernetes.io/control-plane: ""` label to the Node (ADR-0023 D-3).
    ///     Defaults to `false` (backward compatible).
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
        // Attach nodeName to the logger to separate logs between nodes (ADR-0023 D-4).
        var nodeLogger = logger
        nodeLogger[metadataKey: "node"] = .string(config.nodeName)
        self.logger = nodeLogger
        self.isControlPlane = isControlPlane
        self.applyControlPlaneTaint = applyControlPlaneTaint
    }

    // MARK: - Public API

    /// Starts the controller: registers the Node, performs the initial NodeStatus update,
    /// and starts the Lease management loop. Gracefully shuts down on task cancellation.
    ///
    /// In static pod mode (config.staticPodPath is non-nil), absence of the apiserver is tolerated.
    /// This handles the chicken-and-egg problem of the self-hosted CP:
    ///   ensureNode/updateNodeStatus/ensureLease are wrapped in a retry loop so that
    ///   NodeController does not die before the apiserver static Pod started by kanata comes up.
    /// In normal mode (staticPodPath=nil), throws immediately as before (regression guard).
    public func start() async throws {
        logger.info("NodeController starting", metadata: ["node": .string(config.nodeName)])

        // kanata always starts the CP (apiserver/etcd static pods) in the same process,
        // so all NodeControllers including workers must wait until the apiserver is ready.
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

        // NodeStatus raw PUT: use RawRestClient, not SwiftkubeClient, to always merge declaredFeatures.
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

    /// Helper that keeps retrying until the apiserver responds.
    /// Exits immediately on task cancellation. Retry interval is 5s.
    /// No timeout is set because CP boot can take several minutes.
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

    /// Graceful shutdown: PUTs the NotReady condition and exits.
    public func shutdown() async {
        logger.info("NodeController shutdown: setting NotReady", metadata: ["node": .string(config.nodeName)])
        do {
            try await setNodeNotReady()
        } catch {
            logger.warning("Failed to set NotReady on shutdown", metadata: ["error": .string("\(error)")])
        }
    }

    // MARK: - Node registration

    /// Creates the Node if it does not exist; returns the existing Node otherwise.
    /// Node creation is done via rawRestClient as a raw JSON POST because
    /// SwiftkubeClient's encoder can drop metadata.labels.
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

    /// Builds the raw JSON body for Node creation.
    /// Sends a complete Node object including labels, taints, and spec.
    ///
    /// For control-plane nodes (`isControlPlane=true`), adds the
    /// `node-role.kubernetes.io/control-plane: ""` label (ADR-0023 D-3).
    /// Taints are only added when `applyControlPlaneTaint` is true (see below).
    /// `internal` (relaxed from `private`): allows direct taint verification of the create body via @testable import.
    func buildNodeCreateBody() throws -> Data {
        var labels: [String: String] = [
            "kubernetes.io/hostname": config.nodeName,
            "kubernetes.io/os": "linux",
            "kubernetes.io/arch": "arm64",
            "type": "virtual-kubelet",
        ]
        if isControlPlane {
            // control-plane role label. Empty string is the Kubernetes convention.
            labels["node-role.kubernetes.io/control-plane"] = ""
        }
        // Taint policy (kind/kubeadm compatible, ADR-0023):
        //   - Worker nodes: no taint → normal pods without tolerations schedule on them as-is.
        //   - Control-plane nodes: add node-role.kubernetes.io/control-plane:NoSchedule only
        //     in clusters that have workers. In a single-node (CP-only) cluster, omit the taint
        //     (same as kind) so normal pods can also schedule on the CP node (controlled by
        //     applyControlPlaneTaint).
        // The old implementation unconditionally added virtual-kubelet.io/provider:NoSchedule to
        // all nodes, which caused a bug in pure kanata clusters (M24) where normal pods could
        // not schedule at all.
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
    // SwiftkubeModel does not have a declaredFeatures field, so NodeStatus PUT always
    // goes through RawRestClient. Merging declaredFeatures on every PUT prevents it
    // from being erased by the overwrite.

    /// Updates NodeStatus via raw JSON PUT. On 409 Conflict, retries with GET → PUT.
    /// Always merges and sends `declaredFeatures: ["ExtendWebSocketsToKubelet"]`.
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

    /// For graceful shutdown: sets the NotReady condition via raw JSON PUT.
    private func setNodeNotReady() async throws {
        try await updateNodeStatus(ready: false)
    }

    /// Builds the NodeStatus object.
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

    /// Builds the raw JSON body for a NodeStatus update.
    /// Always merges `declaredFeatures: ["ExtendWebSocketsToKubelet"]`.
    /// Preserves existing fields encoded by SwiftkubeModel (addresses, capacity, etc.).
    func buildNodeStatusBody(ready: Bool, node: core.v1.Node, resourceVersion: String) throws -> Data {
        // Use the NodeStatus built by SwiftkubeModel as the base.
        // This ensures capacity / allocatable / addresses / nodeInfo etc. are included.
        let newStatus = buildNodeStatus(ready: ready)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let statusData = try encoder.encode(newStatus)
        var statusDict = (try JSONSerialization.jsonObject(with: statusData) as? [String: Any]) ?? [:]

        // Always merge declaredFeatures (ensure presence, not overwrite)
        statusDict["declaredFeatures"] = ["ExtendWebSocketsToKubelet"]

        // Build allocatable explicitly.
        // The round-trip of SwiftkubeModel's Quantity encoding through JSONSerialization
        // can drop the pods entry, so set it directly as a dictionary.
        let totalCPUs = ProcessInfo.processInfo.activeProcessorCount
        let allocatableCPUs = max(1, totalCPUs - config.reservedCPUs)
        let totalMemBytes = totalPhysicalMemoryBytes()
        let allocatableMemBytes = max(0, totalMemBytes - config.reservedMemoryBytes)
        statusDict["allocatable"] = [
            "cpu": "\(allocatableCPUs)",
            "memory": "\(allocatableMemBytes / 1024)Ki",
            "pods": "110",
        ] as [String: String]

        // Even PUT to the /status subresource overwrites metadata.labels with the body,
        // so include labels explicitly.
        var metadata: [String: Any] = [
            "name": config.nodeName,
            "resourceVersion": resourceVersion,
        ]
        if var labels = node.metadata?.labels, !labels.isEmpty {
            // Carry over existing Node labels and fill in standard labels if missing.
            // kubernetes.io/hostname is required for scheduling and node identity.
            if labels["kubernetes.io/hostname"] == nil {
                labels["kubernetes.io/hostname"] = config.nodeName
            }
            if labels["kubernetes.io/os"] == nil {
                labels["kubernetes.io/os"] = "linux"
            }
            if labels["kubernetes.io/arch"] == nil {
                labels["kubernetes.io/arch"] = "arm64"
            }
            if isControlPlane {
                labels["node-role.kubernetes.io/control-plane"] = ""
            }
            metadata["labels"] = labels as [String: String]
        } else {
            // If the Node has no labels, still add kanata's default labels (ADR-0023 D-3).
            var defaultLabels: [String: String] = [
                "kubernetes.io/hostname": config.nodeName,
                "kubernetes.io/os": "linux",
                "kubernetes.io/arch": "arm64",
                "type": "virtual-kubelet",
            ]
            if isControlPlane {
                defaultLabels["node-role.kubernetes.io/control-plane"] = ""
            }
            metadata["labels"] = defaultLabels
        }

        // When NodeRestriction is enabled, omitting spec.taints from the body causes
        // NodeRestriction to interpret it as "remove taints" and return 403.
        // Include the fetched node's taints verbatim (copying everything including
        // auto-managed taints such as node.kubernetes.io/not-ready).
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

    /// Creates the Lease via raw JSON POST if it does not exist.
    /// SwiftkubeClient's `createLease` cannot send the MicroTime format
    /// (`2006-01-02T15:04:05.000000Z`) because `.iso8601` only appends `Z`,
    /// so POST is done via raw REST instead.
    func ensureLease() async throws {
        // GET: use SwiftkubeClient to retrieve resourceVersion (decoding is fine)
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

    /// Loop that continuously renews the Lease. Exits on task cancellation.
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

    /// Updates the Lease's renewTime to the current time (raw JSON PUT + conflict retry).
    func renewLease() async throws {
        let maxRetries = 3
        let path = "/apis/coordination.k8s.io/v1/namespaces/\(leaseNamespace)/leases/\(config.nodeName)"
        for attempt in 1...maxRetries {
            // GET to retrieve the current resourceVersion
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

    /// Generates a MicroTime format string.
    /// Required format for Kubernetes: `2006-01-02T15:04:05.000000Z`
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

    /// Builds the raw JSON body for the Lease.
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
        // macOS does not have /proc/sys/kernel/random/boot_id.
        // Use kern.bootsessionuuid as a substitute for the kernel boot UUID.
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
        // Use the Hardware UUID as IOPlatformUUID (a stable value equivalent to man sysctl)
        var name = [CTL_KERN, KERN_HOSTNAME]
        var buf = [UInt8](repeating: 0, count: 256)
        var size = buf.count
        sysctl(&name, 2, &buf, &size, nil, 0)
        // A deterministic UUID seeded from the hostname would also work, but hostname-based is used here for environments where IOKit is unavailable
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
