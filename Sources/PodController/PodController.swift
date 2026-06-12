import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeClient
import SwiftkubeModel

// MARK: - K8sEventClient

/// SwiftkubeClient の Event 作成を抽象化するプロトコル。
public protocol K8sEventClient: Sendable {
    func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event
}

extension KubernetesClient: K8sEventClient {
    public func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event {
        try await namespaceScoped(for: core.v1.Event.self).create(inNamespace: .namespace(namespace), event)
    }
}

// MARK: - PodController

/// Pod の watch → reconcile → status/Event PUT を管理するコントローラ。
///
/// 責務:
/// - `PodInformer` からのイベントをワークキューに積む
/// - 非対応フィールドを検出して Pod Failed + Event を記録する
/// - 対応フィールドの Pod を `PodRuntime` に渡して起動・削除する
/// - Pod status を raw JSON PUT (+ conflict リトライ) で更新する
/// - Kubernetes Event を発行する (Pulling/Pulled/Created/Started/Killing)
public actor PodController {
    private let config: KanataConfig
    private let podClient: any K8sPodClient
    private let eventClient: any K8sEventClient
    private let rawRestClient: any RawRestClient
    private let podRuntime: any PodRuntime
    private let logger: Logger

    public init(
        config: KanataConfig,
        podClient: any K8sPodClient,
        eventClient: any K8sEventClient,
        rawRestClient: any RawRestClient,
        podRuntime: any PodRuntime,
        logger: Logger
    ) {
        self.config = config
        self.podClient = podClient
        self.eventClient = eventClient
        self.rawRestClient = rawRestClient
        self.podRuntime = podRuntime
        self.logger = logger
    }

    // MARK: - Public API

    /// コントローラを起動する。タスクキャンセルで停止。
    public func start() async throws {
        logger.info("PodController starting", metadata: ["node": .string(config.nodeName)])

        // kanata 再起動後に生存 shim を再接続
        let recovered = (try? await podRuntime.recoverPods()) ?? []
        if !recovered.isEmpty {
            logger.info("PodController: recovered pods",
                        metadata: ["count": .stringConvertible(recovered.count)])
        }

        let (eventStream, continuation) = AsyncStream<PodWatchEvent>.makeStream()
        let informer = PodInformer(
            podClient: podClient,
            nodeName: config.nodeName,
            logger: logger,
            eventContinuation: continuation
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                await informer.run()
            }
            group.addTask { [self] in
                try await self.runReconcileLoop(events: eventStream)
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    // MARK: - Reconcile loop

    private func runReconcileLoop(events: AsyncStream<PodWatchEvent>) async throws {
        for await event in events {
            try Task.checkCancellation()
            do {
                try await reconcile(event: event)
            } catch {
                logger.warning("PodController: reconcile error",
                               metadata: ["error": .string("\(error)")])
            }
        }
    }

    private func reconcile(event: PodWatchEvent) async throws {
        switch event {
        case .added(let pod), .modified(let pod):
            try await reconcilePod(pod)
        case .deleted(let pod):
            try await reconcileDeletedPod(pod)
        }
    }

    /// Pod の追加・変更を処理する。
    private func reconcilePod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        // kube-system / kube-public / kube-node-lease の Pod はスキップ。
        // DaemonSet(kindnet 等)が virtual-kubelet Node にスケジュールされる場合があるが、
        // これらは VM で実行できないため無視する。
        let systemNamespaces: Set<String> = ["kube-system", "kube-public", "kube-node-lease"]
        if systemNamespaces.contains(namespace) {
            logger.debug("PodController: skipping system namespace pod",
                         metadata: ["namespace": .string(namespace), "name": .string(name)])
            return
        }

        // deletionTimestamp がセットされていたら graceful 削除フロー
        if pod.metadata?.deletionTimestamp != nil {
            logger.info("PodController: deletionTimestamp detected",
                        metadata: ["namespace": .string(namespace), "name": .string(name)])
            // PodRuntime に pod が存在しない場合は既に停止済み。
            // Succeeded の status が既に PUT 済みのため再度 stop → status PUT は不要。
            // この確認なしで stopPodGracefully を呼ぶと、PUT が watch イベントを起こして
            // deletionTimestamp ループになる。
            let existingStatus = try? await podRuntime.getPodStatus(uid: uid)
            guard existingStatus != nil else {
                logger.debug("PodController: pod already stopped, skipping",
                             metadata: ["namespace": .string(namespace), "name": .string(name)])
                return
            }
            let gracePeriod = Duration.seconds(Int(pod.spec?.terminationGracePeriodSeconds ?? 30))
            try await stopPodGracefully(pod: pod, gracePeriod: gracePeriod)
            return
        }

        // 非対応フィールドのバリデーション
        if let reason = validatePodSpec(pod) {
            logger.warning("PodController: unsupported field, failing pod",
                           metadata: ["uid": .string(uid), "reason": .string(reason)])
            try await failPod(pod: pod, reason: reason)
            try await emitEvent(pod: pod, reason: "UnsupportedField",
                                message: reason, eventType: "Warning")
            return
        }

        // 既に Running なら何もしない(冪等)
        if let status = try await podRuntime.getPodStatus(uid: uid),
           status.phase == "Running" {
            return
        }

        // Pod を起動する
        try await startPod(pod)
    }

    /// Pod の削除を処理する。
    private func reconcileDeletedPod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace else { return }
        let systemNamespaces: Set<String> = ["kube-system", "kube-public", "kube-node-lease"]
        if systemNamespaces.contains(namespace) { return }
        let gracePeriod = Duration.seconds(Int(pod.spec?.terminationGracePeriodSeconds ?? 30))
        do {
            try await podRuntime.stopPod(uid: uid, gracePeriod: gracePeriod)
        } catch PodRuntimeError.podNotFound {
            // 既に停止済みなので無視
        }
    }

    // MARK: - Pod lifecycle

    private func startPod(_ pod: core.v1.Pod) async throws {
        guard let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        try await emitEvent(pod: pod, reason: "Pulling", message: "Pulling images", eventType: "Normal")

        let spec = try buildPodSpec(pod)
        logger.info("PodController: starting pod",
                    metadata: ["namespace": .string(namespace), "name": .string(name)])

        try await emitEvent(pod: pod, reason: "Pulled", message: "Images pulled", eventType: "Normal")
        try await emitEvent(pod: pod, reason: "Created", message: "Pod VM created", eventType: "Normal")

        let status: PodRuntimeStatus
        do {
            status = try await podRuntime.startPod(pod: spec)
        } catch {
            logger.error("PodController: startPod failed",
                         metadata: ["namespace": .string(namespace), "name": .string(name),
                                    "error": .string("\(error)")])
            try await failPod(pod: pod, reason: "StartFailed: \(error)")
            return
        }

        try await emitEvent(pod: pod, reason: "Started", message: "Pod VM started", eventType: "Normal")
        try await updatePodStatus(pod: pod, runtimeStatus: status)
    }

    private func stopPodGracefully(pod: core.v1.Pod, gracePeriod: Duration) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }
        try await emitEvent(pod: pod, reason: "Killing",
                            message: "Stopping pod with grace period \(gracePeriod)",
                            eventType: "Normal")
        do {
            try await podRuntime.stopPod(uid: uid, gracePeriod: gracePeriod)
        } catch PodRuntimeError.podNotFound {
            // 既に停止済みなので無視
        }
        // VM 停止完了後に status を Succeeded に更新する。
        let succeeded = PodRuntimeStatus(
            podUID: uid,
            phase: "Succeeded",
            podIP: nil,
            containerStatuses: [],
            startTime: nil
        )
        try await updatePodStatus(pod: pod, runtimeStatus: succeeded)
        // kube-apiserver に Pod の削除を完了させる。
        // virtual kubelet は stopPod 完了後に Pod を自分で DELETE することで
        // kube-apiserver が Pod オブジェクトを削除する。
        // (phase: Succeeded の PUT だけでは kube-apiserver は Pod を自動削除しない)
        do {
            try await podClient.deletePod(namespace: namespace, name: name)
            logger.info("PodController: pod deleted from apiserver",
                        metadata: ["namespace": .string(namespace), "name": .string(name)])
        } catch {
            logger.warning("PodController: pod delete from apiserver failed",
                           metadata: ["namespace": .string(namespace), "name": .string(name),
                                      "error": .string("\(error)")])
        }
    }

    // MARK: - PodSpec builder

    private func buildPodSpec(_ pod: core.v1.Pod) throws -> PodSpec {
        let uid = pod.metadata?.uid ?? ""
        let namespace = pod.metadata?.namespace ?? "default"
        let name = pod.metadata?.name ?? ""

        let containers = (pod.spec?.containers ?? []).map { c in
            ContainerSpec(
                name: c.name,
                image: c.image ?? "",
                command: c.command ?? [],
                args: c.args ?? [],
                env: Dictionary(uniqueKeysWithValues: (c.env ?? []).compactMap { e -> (String, String)? in
                    guard let v = e.value else { return nil }
                    return (e.name, v)
                })
            )
        }

        // resources のリクエスト合計からスペックを決める(簡易実装)
        var cpus = 1
        var memoryBytes: Int64 = 512 * 1024 * 1024
        for c in pod.spec?.containers ?? [] {
            if let cpuStr = c.resources?.requests?["cpu"]?.description {
                cpus = max(cpus, parseCPU(cpuStr))
            }
            if let memStr = c.resources?.requests?["memory"]?.description {
                memoryBytes = max(memoryBytes, parseMemory(memStr))
            }
        }

        return PodSpec(
            uid: uid,
            namespace: namespace,
            name: name,
            containers: containers,
            cpus: cpus,
            memoryBytes: memoryBytes
        )
    }

    // MARK: - Pod status PUT

    /// Pod status を raw JSON PUT で更新する。409 conflict は 5 回リトライ。
    private func updatePodStatus(pod: core.v1.Pod, runtimeStatus: PodRuntimeStatus) async throws {
        guard let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        let path = "/api/v1/namespaces/\(namespace)/pods/\(name)/status"
        let maxRetries = 5
        for attempt in 1...maxRetries {
            let current: core.v1.Pod
            do {
                current = try await podClient.getPod(namespace: namespace, name: name)
            } catch {
                logger.warning("PodController: getPod failed for status update",
                               metadata: ["error": .string("\(error)")])
                return
            }
            guard let rv = current.metadata?.resourceVersion else { return }

            let body = try buildPodStatusBody(pod: current, runtimeStatus: runtimeStatus, resourceVersion: rv)
            let resp = try await rawRestClient.put(path: path, body: body)
            if resp.statusCode == 409 {
                if attempt < maxRetries { continue }
                throw PodControllerError.podStatusPutFailed(statusCode: 409)
            }
            guard (200..<300).contains(resp.statusCode) else {
                let bodyStr = resp.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                logger.error("PodController: Pod status PUT failed",
                             metadata: ["statusCode": .stringConvertible(resp.statusCode),
                                        "body": .string(bodyStr)])
                throw PodControllerError.podStatusPutFailed(statusCode: resp.statusCode)
            }
            logger.debug("PodController: Pod status updated",
                         metadata: ["namespace": .string(namespace), "name": .string(name),
                                    "phase": .string(runtimeStatus.phase)])
            return
        }
    }

    private func failPod(pod: core.v1.Pod, reason: String) async throws {
        let failed = PodRuntimeStatus(
            podUID: pod.metadata?.uid ?? "",
            phase: "Failed",
            podIP: nil,
            containerStatuses: [],
            startTime: Date()
        )
        try await updatePodStatus(pod: pod, runtimeStatus: failed)
    }

    private func buildPodStatusBody(pod: core.v1.Pod, runtimeStatus: PodRuntimeStatus, resourceVersion: String) throws -> Data {
        let namespace = pod.metadata?.namespace ?? "default"
        let name = pod.metadata?.name ?? ""
        let now = iso8601String(Date())

        var containerStatuses: [[String: Any]] = []
        for cs in runtimeStatus.containerStatuses {
            var stateDict: [String: Any] = [:]
            if cs.ready, let startedAt = cs.startedAt {
                stateDict["running"] = ["startedAt": iso8601String(startedAt)] as [String: Any]
            } else {
                stateDict["terminated"] = ["exitCode": 0, "reason": "Completed"] as [String: Any]
            }
            containerStatuses.append([
                "name": cs.name,
                "ready": cs.ready,
                "restartCount": Int(cs.restartCount),
                "image": cs.image,
                "imageID": cs.imageID,
                "containerID": cs.containerID,
                "state": stateDict,
            ] as [String: Any])
        }

        var statusDict: [String: Any] = [
            "phase": runtimeStatus.phase,
            "containerStatuses": containerStatuses,
        ]
        if let podIP = runtimeStatus.podIP {
            statusDict["podIP"] = podIP
            statusDict["podIPs"] = [["ip": podIP] as [String: Any]]
        }
        if let startTime = runtimeStatus.startTime {
            statusDict["startTime"] = iso8601String(startTime)
        }

        // conditions
        let isRunning = runtimeStatus.phase == "Running"
        statusDict["conditions"] = [
            ["type": "Ready", "status": isRunning ? "True" : "False",
             "lastTransitionTime": now] as [String: Any],
            ["type": "ContainersReady", "status": isRunning ? "True" : "False",
             "lastTransitionTime": now] as [String: Any],
            ["type": "Initialized", "status": "True", "lastTransitionTime": now] as [String: Any],
            ["type": "PodScheduled", "status": "True", "lastTransitionTime": now] as [String: Any],
        ]

        let body: [String: Any] = [
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": [
                "name": name,
                "namespace": namespace,
                "resourceVersion": resourceVersion,
            ] as [String: Any],
            "status": statusDict,
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    // MARK: - Event emit

    private func emitEvent(pod: core.v1.Pod, reason: String, message: String, eventType: String) async throws {
        let namespace = pod.metadata?.namespace ?? "default"
        let podName = pod.metadata?.name ?? ""
        let uid = pod.metadata?.uid ?? ""
        let now = Date()

        let event = core.v1.Event(
            metadata: meta.v1.ObjectMeta(
                generateName: "\(podName).",
                namespace: namespace
            ),
            action: reason,
            eventTime: now,
            involvedObject: core.v1.ObjectReference(
                apiVersion: "v1",
                kind: "Pod",
                name: podName,
                namespace: namespace,
                uid: uid
            ),
            message: message,
            reason: reason,
            reportingComponent: "kanata",
            reportingInstance: config.nodeName,
            source: core.v1.EventSource(
                component: "kanata",
                host: config.nodeName
            ),
            type: eventType
        )
        do {
            _ = try await eventClient.createEvent(namespace: namespace, event)
        } catch {
            logger.warning("PodController: event emit failed",
                           metadata: ["reason": .string(reason), "error": .string("\(error)")])
        }
    }

    // MARK: - Unsupported field validation

    /// README §スコープ外 の非対応フィールドを検出する。
    /// 問題があれば理由文字列、なければ nil を返す。
    func validatePodSpec(_ pod: core.v1.Pod) -> String? {
        guard let spec = pod.spec else { return nil }

        // hostNetwork / hostPID / hostIPC
        if spec.hostNetwork == true { return "hostNetwork is not supported" }
        if spec.hostPID == true { return "hostPID is not supported" }
        if spec.hostIPC == true { return "hostIPC is not supported" }

        // コンテナ単位の非対応フィールド
        for c in spec.containers + (spec.initContainers ?? []) {
            if let sc = c.securityContext {
                if sc.privileged == true {
                    return "privileged container '\(c.name)' is not supported"
                }
                if !(sc.capabilities?.add?.isEmpty ?? true) {
                    return "capabilities.add in container '\(c.name)' is not supported"
                }
                if sc.seccompProfile != nil {
                    return "seccompProfile in container '\(c.name)' is not supported"
                }
                if sc.seLinuxOptions != nil {
                    return "seLinuxOptions in container '\(c.name)' is not supported"
                }
            }
            // hostPath ボリューム
            for vm in c.volumeMounts ?? [] {
                let volName = vm.name
                if let vol = spec.volumes?.first(where: { $0.name == volName }),
                   vol.hostPath != nil {
                    return "hostPath volume '\(volName)' in container '\(c.name)' is not supported"
                }
            }
        }

        // Pod レベルの securityContext
        if let psc = spec.securityContext {
            if psc.seccompProfile != nil { return "pod seccompProfile is not supported" }
            if psc.seLinuxOptions != nil { return "pod seLinuxOptions is not supported" }
        }

        return nil
    }

    // MARK: - Helpers

    private func iso8601String(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
                      c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// CPU 文字列 ("500m", "2") → コア数(最小 1)
    private func parseCPU(_ s: String) -> Int {
        if s.hasSuffix("m"), let m = Int(s.dropLast()) {
            return max(1, (m + 999) / 1000)
        }
        return Int(s) ?? 1
    }

    /// メモリ文字列 ("512Mi", "1Gi", "1073741824") → バイト数
    private func parseMemory(_ s: String) -> Int64 {
        let suffixes: [(String, Int64)] = [
            ("Ki", 1024), ("Mi", 1024 * 1024), ("Gi", 1024 * 1024 * 1024),
            ("K", 1000), ("M", 1000 * 1000), ("G", 1000 * 1000 * 1000),
        ]
        for (suffix, mult) in suffixes {
            if s.hasSuffix(suffix), let v = Int64(s.dropLast(suffix.count)) {
                return v * mult
            }
        }
        return Int64(s) ?? (512 * 1024 * 1024)
    }
}

// MARK: - PodControllerError

public enum PodControllerError: Error, CustomStringConvertible {
    case podStatusPutFailed(statusCode: Int)

    public var description: String {
        switch self {
        case .podStatusPutFailed(let code):
            return "Pod status PUT failed with HTTP \(code)"
        }
    }
}
