// PodRuntimeImpl — PodRuntime プロトコルの本実装
//
// 責務:
//   - kanata-pod-shim を spawn して CreatePod RPC を送信
//   - run-dir (default ~/.kanata/run) に socket/pid/ip ファイルを永続化
//   - kanata 再起動後に生存 shim を再接続 (recoverPods)
//   - IP プールを podSubnet から管理 (.2 〜 .254)
//
// run-dir のデフォルトは ~/.kanata/run (非 root で書ける)。
// M8 で launchd 化して root 運用する際は /var/run/kanata に変更すること。
//
// shim 起動フロー:
//   1. IP を割り当て
//   2. Process.run() で kanata-pod-shim を spawn
//   3. stdout から "READY:<socketPath>:" を待つ (30s タイムアウト)
//   4. CreatePod RPC を送信 → 応答で Running とみなす
//   5. run-dir にメタデータを永続化

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging

// MARK: - PodRuntimeImpl

public actor PodRuntimeImpl: PodRuntime {
    private let shimBinary: String
    private let kernelPath: String
    private let artifactsDir: String
    private let netdService: String
    private let runDir: String
    private let podSubnet: String   // e.g. "192.168.200.0"
    private let logger: Logger

    // 生存中の shim 情報
    private var runningShims: [String: ShimEntry] = [:]  // uid → entry
    // 割り当て済み IP セット
    private var allocatedIPs: Set<String> = []

    public init(
        shimBinary: String,
        kernelPath: String,
        artifactsDir: String = ".artifacts",
        netdService: String = "io.kanata.netd",
        // デフォルトは ~/.kanata/run (非 root で書ける)。M8 launchd 化後は /var/run/kanata に変更。
        runDir: String = "\(NSHomeDirectory())/.kanata/run",
        podSubnet: String = "192.168.200.0",
        logger: Logger
    ) {
        self.shimBinary = shimBinary
        self.kernelPath = kernelPath
        self.artifactsDir = artifactsDir
        self.netdService = netdService
        self.runDir = runDir
        self.podSubnet = podSubnet
        self.logger = logger
    }

    // MARK: - startPod

    public func startPod(pod: PodSpec) async throws -> PodRuntimeStatus {
        try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)

        // IP 割り当て
        let ip = try allocateIP(uid: pod.uid)
        let socketPath = "\(runDir)/\(pod.uid).sock"
        let pidFilePath = "\(runDir)/\(pod.uid).pid"

        logger.info("PodRuntime: starting pod", metadata: [
            "uid": .string(pod.uid),
            "ip": .string(ip),
            "socket": .string(socketPath),
        ])

        // shim spawn — 失敗時は必ず IP を解放する
        let proc: Process
        do {
            proc = try spawnShim(uid: pod.uid, socketPath: socketPath, pidFilePath: pidFilePath)
        } catch {
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "spawn failed: \(error)")
        }

        // READY 待ち (30s)
        guard await waitForReady(process: proc, timeout: 30) else {
            proc.terminate()
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "READY timeout")
        }
        logger.info("PodRuntime: shim READY", metadata: ["uid": .string(pod.uid)])

        // CreatePod RPC
        let createResp: ShimV1_CreatePodResponse
        do {
            createResp = try await callCreatePod(
                socketPath: socketPath,
                pod: pod,
                assignedIP: ip
            )
        } catch {
            proc.terminate()
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "CreatePod RPC: \(error)")
        }

        let bootTime = Date(timeIntervalSince1970: TimeInterval(createResp.bootTime))

        // メタデータ永続化
        persistMeta(uid: pod.uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod)

        let entry = ShimEntry(
            uid: pod.uid,
            process: proc,
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: ip,
            bootTime: bootTime,
            pod: pod,
            recoveredPID: nil
        )
        runningShims[pod.uid] = entry

        logger.info("PodRuntime: pod running", metadata: [
            "uid": .string(pod.uid),
            "ip": .string(ip),
            "boot_time": .string("\(createResp.bootTime)"),
        ])

        return makeRunningStatus(pod: pod, ip: ip, bootTime: bootTime)
    }

    // MARK: - stopPod

    public func stopPod(uid: String, gracePeriod: Duration) async throws {
        guard let entry = runningShims[uid] else {
            throw PodRuntimeError.podNotFound(uid: uid)
        }

        logger.info("PodRuntime: stopping pod", metadata: [
            "uid": .string(uid),
            "grace": .string("\(gracePeriod)"),
        ])

        // StopPod RPC (best-effort)
        let graceSeconds = UInt32((gracePeriod.components.seconds).clamped(to: 0...3600))
        do {
            var req = ShimV1_StopPodRequest()
            req.gracePeriodSeconds = graceSeconds
            _ = try await callStopPod(socketPath: entry.socketPath, request: req)
        } catch {
            logger.warning("PodRuntime: StopPod RPC failed, falling back to SIGTERM",
                           metadata: ["uid": .string(uid), "error": "\(error)"])
        }

        // grace 待ち → SIGKILL
        let graceNanos = UInt64(graceSeconds) * 1_000_000_000
        try? await Task.sleep(nanoseconds: graceNanos + 500_000_000)
        if entry.isAlive {
            logger.info("PodRuntime: grace expired, sending SIGKILL", metadata: ["uid": .string(uid)])
            entry.process.terminate()
        }

        cleanup(entry: entry)
    }

    // MARK: - getPodStatus

    public func getPodStatus(uid: String) async throws -> PodRuntimeStatus? {
        guard let entry = runningShims[uid] else {
            // run-dir からメタデータを読んで再接続を試みる
            return try await tryRecover(uid: uid)
        }

        guard entry.isAlive else {
            logger.warning("PodRuntime: shim process died", metadata: ["uid": .string(uid)])
            cleanup(entry: entry)
            return nil
        }

        guard let statusResp = await callStatus(socketPath: entry.socketPath) else {
            return nil
        }

        return statusFromResponse(statusResp, pod: entry.pod, ip: entry.assignedIP, bootTime: entry.bootTime)
    }

    // MARK: - recoverPods

    public func recoverPods() async throws -> [PodRuntimeStatus] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: runDir) else { return [] }

        var recovered: [PodRuntimeStatus] = []

        // run-dir の *.meta ファイルを走査
        guard let contents = try? fm.contentsOfDirectory(atPath: runDir) else { return [] }
        for file in contents where file.hasSuffix(".meta") {
            let metaPath = "\(runDir)/\(file)"
            guard let meta = readMeta(path: metaPath) else { continue }

            let uid = meta.uid

            // PID が生存しているか確認
            guard let pidStr = try? String(contentsOfFile: meta.pidFilePath, encoding: .utf8),
                  let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  kill(pid, 0) == 0
            else {
                logger.info("PodRuntime: stale shim (pid dead)", metadata: ["uid": .string(uid)])
                try? fm.removeItem(atPath: metaPath)
                continue
            }

            // Status RPC を試みる
            guard let statusResp = await callStatus(socketPath: meta.socketPath) else {
                logger.warning("PodRuntime: shim alive but Status RPC failed",
                               metadata: ["uid": .string(uid)])
                continue
            }

            // IP を再登録
            allocatedIPs.insert(meta.ip)

            let bootTime = Date(timeIntervalSince1970: TimeInterval(statusResp.bootTime))
            // recoverPods では Process を再スポーンしない。
            // dummyProc は isRunning=false なので isAlive では recoveredPID で確認する。
            let dummyProc = Process()
            let entry = ShimEntry(
                uid: uid,
                process: dummyProc,
                socketPath: meta.socketPath,
                pidFilePath: meta.pidFilePath,
                assignedIP: meta.ip,
                bootTime: bootTime,
                pod: meta.pod,
                recoveredPID: pid
            )
            runningShims[uid] = entry

            let status = statusFromResponse(
                statusResp, pod: meta.pod, ip: meta.ip, bootTime: bootTime)
            recovered.append(status)

            logger.info("PodRuntime: recovered pod", metadata: [
                "uid": .string(uid),
                "ip": .string(meta.ip),
            ])
        }

        return recovered
    }

    // MARK: - Private: shim spawn

    private func spawnShim(uid: String, socketPath: String, pidFilePath: String) throws -> Process {
        try? FileManager.default.removeItem(atPath: socketPath)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shimBinary)
        proc.arguments = [
            "--socket-path", socketPath,
            "--pod-uid", uid,
            "--pid-file", pidFilePath,
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.standardError
        try proc.run()
        // pipe を proc に関連付けて lifetime を保持
        objc_setAssociatedObject(proc, &AssocKey.pipe, pipe, .OBJC_ASSOCIATION_RETAIN)
        logger.debug("shim spawned", metadata: [
            "pid": "\(proc.processIdentifier)",
            "uid": .string(uid),
        ])
        return proc
    }

    private func waitForReady(process: Process, timeout: TimeInterval) async -> Bool {
        guard let pipe = objc_getAssociatedObject(process, &AssocKey.pipe) as? Pipe else {
            return false
        }
        let fh = pipe.fileHandleForReading
        let deadline = Date().addingTimeInterval(timeout)

        // ブロッキング read を detached Task で隔離し、タイムアウトは Task.sleep で管理する。
        // readabilityHandler と別 Task の両方から var を参照するとSwift 6 strict concurrency エラーになるため、
        // 単純な timeout race パターンに変更。
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                // EOF またはプロセス終了まで行を読み続ける
                var buf = ""
                while true {
                    let data = fh.availableData
                    if data.isEmpty {
                        // availableData が空 == EOF or pipe closed
                        return false
                    }
                    buf += String(data: data, encoding: .utf8) ?? ""
                    for line in buf.components(separatedBy: "\n") {
                        if line.hasPrefix("READY:") { return true }
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if Task.isCancelled { return false }
                }
            }
            group.addTask {
                // タイムアウト番兵
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                return false
            }

            // いずれかが最初に返した値を採用して残りをキャンセル
            var result = false
            for await value in group {
                result = value
                group.cancelAll()
                break
            }
            return result
        }
    }

    // MARK: - Private: gRPC calls

    private func callCreatePod(
        socketPath: String,
        pod: PodSpec,
        assignedIP: String
    ) async throws -> ShimV1_CreatePodResponse {
        var req = ShimV1_CreatePodRequest()
        req.podUID = pod.uid
        req.podName = pod.name
        req.namespace = pod.namespace
        req.assignedIP = assignedIP
        req.netdService = netdService
        req.kernelPath = kernelPath
        req.artifactsDir = artifactsDir

        if let c = pod.containers.first {
            var spec = ShimV1_ContainerSpec()
            spec.id = c.name
            spec.image = c.image
            spec.command = c.command
            spec.args = c.args
            spec.env = c.env.map { "\($0.key)=\($0.value)" }
            spec.cpuMilli = Int64(pod.cpus) * 1000
            spec.memoryBytes = pod.memoryBytes
            req.container = spec
        }

        return try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)
            var opts = GRPCCore.CallOptions.defaults
            opts.timeout = .seconds(300)
            return try await client.createPod(req, options: opts)
        }
    }

    private func callStopPod(
        socketPath: String,
        request: ShimV1_StopPodRequest
    ) async throws -> ShimV1_StopPodResponse {
        try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)
            return try await client.stopPod(request)
        }
    }

    private func callStatus(socketPath: String) async -> ShimV1_StatusResponse? {
        do {
            return try await withGRPCClient(
                transport: .http2NIOPosix(
                    target: .unixDomainSocket(path: socketPath),
                    transportSecurity: .plaintext
                )
            ) { grpcClient in
                let client = PodShim.Client(wrapping: grpcClient)
                return try await client.status()
            }
        } catch {
            logger.debug("Status RPC failed", metadata: ["socket": .string(socketPath), "error": "\(error)"])
            return nil
        }
    }

    // MARK: - Internal: テスト用

    /// recoverPods 後に allocatedIPs が正しく再構築されているかテストで確認するためのアクセサ。
    internal var allocatedIPsForTesting: Set<String> { allocatedIPs }

    // MARK: - Private: IP management

    private func allocateIP(uid: String) throws -> String {
        let parts = podSubnet.components(separatedBy: ".")
        guard parts.count == 4 else {
            throw PodRuntimeError.ipAllocationFailed(uid: uid)
        }
        let prefix = parts.prefix(3).joined(separator: ".")
        // .1 はゲートウェイ、.2〜.254 を Pod に割り当て
        for i in 2...254 {
            let candidate = "\(prefix).\(i)"
            if !allocatedIPs.contains(candidate) {
                allocatedIPs.insert(candidate)
                return candidate
            }
        }
        throw PodRuntimeError.ipAllocationFailed(uid: uid)
    }

    private func releaseIP(_ ip: String) {
        allocatedIPs.remove(ip)
    }

    // MARK: - Private: metadata persistence

    private func persistMeta(uid: String, ip: String, socketPath: String, pidFilePath: String, pod: PodSpec) {
        let metaPath = "\(runDir)/\(uid).meta"
        // containers は name/image/command/args/env を保存する
        let containersJSON: [[String: Any]] = pod.containers.map { c in
            [
                "name": c.name,
                "image": c.image,
                "command": c.command,
                "args": c.args,
                "env": c.env.map { "\($0.key)=\($0.value)" },
            ] as [String: Any]
        }
        let dict: [String: Any] = [
            "uid": uid,
            "namespace": pod.namespace,
            "name": pod.name,
            "ip": ip,
            "socketPath": socketPath,
            "pidFilePath": pidFilePath,
            "containers": containersJSON,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: URL(fileURLWithPath: metaPath))
        }
    }

    private struct ShimMeta {
        let uid: String
        let ip: String
        let socketPath: String
        let pidFilePath: String
        let pod: PodSpec
    }

    private func readMeta(path: String) -> ShimMeta? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uid = dict["uid"] as? String,
              let ip = dict["ip"] as? String,
              let socketPath = dict["socketPath"] as? String,
              let pidFilePath = dict["pidFilePath"] as? String
        else { return nil }

        let namespace = dict["namespace"] as? String ?? "default"
        let name = dict["name"] as? String ?? uid

        var containers: [ContainerSpec] = []
        if let raw = dict["containers"] as? [[String: Any]] {
            containers = raw.compactMap { c -> ContainerSpec? in
                guard let cname = c["name"] as? String,
                      let image = c["image"] as? String
                else { return nil }
                let command = c["command"] as? [String] ?? []
                let args = c["args"] as? [String] ?? []
                let envPairs = c["env"] as? [String] ?? []
                let env = Dictionary(uniqueKeysWithValues: envPairs.compactMap { pair -> (String, String)? in
                    let parts = pair.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { return nil }
                    return (String(parts[0]), String(parts[1]))
                })
                return ContainerSpec(name: cname, image: image, command: command, args: args, env: env)
            }
        }

        let pod = PodSpec(uid: uid, namespace: namespace, name: name, containers: containers)
        return ShimMeta(uid: uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod)
    }

    // MARK: - Private: status helpers

    private func makeRunningStatus(pod: PodSpec, ip: String, bootTime: Date) -> PodRuntimeStatus {
        PodRuntimeStatus(
            podUID: pod.uid,
            phase: "Running",
            podIP: ip,
            containerStatuses: pod.containers.map { c in
                ContainerRuntimeStatus(
                    name: c.name,
                    ready: true,
                    image: c.image,
                    imageID: "\(c.image)@sha256:kanata",
                    containerID: "kanata://\(pod.uid)/\(c.name)",
                    startedAt: bootTime
                )
            },
            startTime: bootTime
        )
    }

    private func statusFromResponse(
        _ resp: ShimV1_StatusResponse,
        pod: PodSpec,
        ip: String,
        bootTime: Date
    ) -> PodRuntimeStatus {
        let phase: String
        switch resp.vmState {
        case "running": phase = "Running"
        case "stopped": phase = "Succeeded"
        default: phase = "Pending"
        }

        let containerStatuses = resp.containers.map { cs in
            let ready = cs.state == "running"
            return ContainerRuntimeStatus(
                name: cs.id,
                ready: ready,
                restartCount: 0,
                image: pod.containers.first(where: { $0.name == cs.id })?.image ?? "",
                imageID: "",
                containerID: "kanata://\(pod.uid)/\(cs.id)",
                startedAt: ready ? bootTime : nil
            )
        }

        return PodRuntimeStatus(
            podUID: pod.uid,
            phase: phase,
            podIP: ip,
            containerStatuses: containerStatuses.isEmpty
                ? makeRunningStatus(pod: pod, ip: ip, bootTime: bootTime).containerStatuses
                : containerStatuses,
            startTime: bootTime
        )
    }

    private func tryRecover(uid: String) async throws -> PodRuntimeStatus? {
        let metaPath = "\(runDir)/\(uid).meta"
        guard let meta = readMeta(path: metaPath) else { return nil }

        guard let pidStr = try? String(contentsOfFile: meta.pidFilePath, encoding: .utf8),
              let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
              kill(pid, 0) == 0
        else { return nil }

        guard let statusResp = await callStatus(socketPath: meta.socketPath) else { return nil }

        allocatedIPs.insert(meta.ip)
        let bootTime = Date(timeIntervalSince1970: TimeInterval(statusResp.bootTime))
        let dummyProc = Process()
        let entry = ShimEntry(
            uid: uid,
            process: dummyProc,
            socketPath: meta.socketPath,
            pidFilePath: meta.pidFilePath,
            assignedIP: meta.ip,
            bootTime: bootTime,
            pod: meta.pod,
            recoveredPID: pid
        )
        runningShims[uid] = entry

        return statusFromResponse(statusResp, pod: meta.pod, ip: meta.ip, bootTime: bootTime)
    }

    private func cleanup(entry: ShimEntry) {
        runningShims.removeValue(forKey: entry.uid)
        releaseIP(entry.assignedIP)
        try? FileManager.default.removeItem(atPath: entry.socketPath)
        try? FileManager.default.removeItem(atPath: entry.pidFilePath)
        try? FileManager.default.removeItem(atPath: "\(runDir)/\(entry.uid).meta")
    }
}

// MARK: - ShimEntry

private struct ShimEntry: Sendable {
    let uid: String
    let process: Process
    let socketPath: String
    let pidFilePath: String
    let assignedIP: String
    let bootTime: Date
    let pod: PodSpec
    /// recoverPods で再接続した場合のシム PID。
    /// この場合 process は dummyProc (isRunning=false) なので PID で生存確認する。
    let recoveredPID: Int32?

    /// シムが生存しているかを確認する。
    /// 通常起動: process.isRunning、recoverPods 再接続: kill(recoveredPID, 0) == 0 で確認。
    var isAlive: Bool {
        if let pid = recoveredPID {
            return kill(pid, 0) == 0
        }
        return process.isRunning
    }
}

// MARK: - AssocKey

private enum AssocKey {
    nonisolated(unsafe) static var pipe = 0
}

// MARK: - Comparable extension for clamped

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
