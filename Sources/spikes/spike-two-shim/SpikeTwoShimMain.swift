// spike-two-shim — ADR-0008 実プロセス境界ゲート + #17 二 shim プローブ
//
// 検証シナリオ:
//   前提: kanata-netd が launchd Mach service (io.kanata.netd) として起動済み
//         サブネット 192.168.200.0/24
//
//   1. kanata-pod-shim を 2 プロセス spawn
//      - Shim-A: nginx:alpine、IP 192.168.200.10
//      - Shim-B: alpine:3.21、コマンド "wget -qO- http://192.168.200.10"、IP 192.168.200.11
//   2. 両 shim の READY を待ち、CreatePod RPC を送信
//   3. Shim-B の CreatePod 応答 + Status 確認 (container state / exit code)
//
// 判定:
//   - Shim-B の CreatePod が完了 (boot_time > 0)
//   - Shim-B の Status に container が terminated かつ exit_code == 0
//   → 別プロセスで deserialize した 2 VM が同一 L2 で疎通した証明
//
// ADR-0008 PASS 条件: exit_code == 0 (wget が Pod-A の nginx に到達)

import ArgumentParser
import Darwin
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging

// LoggingSystem.bootstrap は一度だけ
private let _bootstrapOnce: Void = {
    LoggingSystem.bootstrap { label in
        var h = StreamLogHandler.standardError(label: label)
        h.logLevel = .debug
        return h
    }
}()
private func makeLogger(label: String) -> Logger {
    _ = _bootstrapOnce
    return Logger(label: label)
}

@main
@available(macOS 26.0, *)
struct SpikeTwoShim: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-two-shim",
        abstract: "ADR-0008 実プロセス境界ゲート: 2 独立 shim プロセス + VM 間 wget プローブ"
    )

    @Option(help: "kanata-pod-shim バイナリパス")
    var shimBinary: String

    @Option(help: "アーティファクトディレクトリ (.artifacts)")
    var artifactsDir: String = ".artifacts"

    @Option(help: "カーネルパス")
    var kernelPath: String = ".artifacts/kernel/vmlinux"

    @Option(help: "サブネット (netd-install の --subnet と一致)")
    var subnet: String = "192.168.200.0"

    @Option(help: "結果ファイルパス")
    var resultPath: String = "/tmp/two-shim-result.txt"

    @Option(help: "ソケットディレクトリ")
    var runDir: String = "/tmp/kanata-two-shim"

    mutating func run() async throws {
        var log = makeLogger(label: "spike.two.shim")
        log.logLevel = .debug

        try FileManager.default.createDirectory(atPath: runDir,
            withIntermediateDirectories: true)

        let parts = subnet.components(separatedBy: ".")
        let subnetBase = parts.prefix(3).joined(separator: ".")
        let ipA = "\(subnetBase).10"
        let ipB = "\(subnetBase).11"

        let sockA = "\(runDir)/shim-a.sock"
        let sockB = "\(runDir)/shim-b.sock"
        let pidA  = "\(runDir)/shim-a.pid"
        let pidB  = "\(runDir)/shim-b.pid"

        let artifactsAbs = URL(fileURLWithPath: artifactsDir)
            .standardizedFileURL.path
        let kernelAbs = URL(fileURLWithPath: kernelPath)
            .standardizedFileURL.path

        log.info("=== spike-two-shim 開始 ===", metadata: [
            "subnet": .string(subnet),
            "ip_a": .string(ipA),
            "ip_b": .string(ipB),
        ])

        // ---- Shim-A 起動 ----
        log.info("Shim-A 起動 (nginx, IP=\(ipA))")
        let procA = try spawnShim(binary: shimBinary, socketPath: sockA,
                                  podUID: "probe-pod-a", pidFile: pidA, logger: log)
        defer { procA.terminate(); procA.waitUntilExit() }

        guard let readyA = await waitForReady(process: procA, timeout: 30, logger: log) else {
            log.error("Shim-A が READY を返さなかった")
            throw ExitCode.failure
        }
        log.info("Shim-A READY: \(readyA)")

        // ---- Shim-B 起動 ----
        log.info("Shim-B 起動 (alpine wget, IP=\(ipB))")
        let procB = try spawnShim(binary: shimBinary, socketPath: sockB,
                                  podUID: "probe-pod-b", pidFile: pidB, logger: log)
        defer { procB.terminate(); procB.waitUntilExit() }

        guard let readyB = await waitForReady(process: procB, timeout: 30, logger: log) else {
            log.error("Shim-B が READY を返さなかった")
            throw ExitCode.failure
        }
        log.info("Shim-B READY: \(readyB)")

        // ---- CreatePod Shim-A (nginx:alpine) ----
        log.info("CreatePod Shim-A (nginx:alpine)")
        let createA = try await callCreatePod(
            socketPath: sockA,
            podUID: "probe-pod-a",
            assignedIP: ipA,
            image: "docker.io/library/nginx:alpine",
            command: [],
            args: [],
            kernelPath: kernelAbs,
            artifactsDir: artifactsAbs,
            logger: log
        )
        log.info("Shim-A CreatePod 完了", metadata: [
            "assigned_ip": .string(createA.assignedIP),
            "boot_time": "\(createA.bootTime)",
        ])

        // ---- CreatePod Shim-B (alpine wget) ----
        log.info("CreatePod Shim-B (alpine wget → \(ipA))")
        let createB = try await callCreatePod(
            socketPath: sockB,
            podUID: "probe-pod-b",
            assignedIP: ipB,
            image: "docker.io/library/alpine:3.21",
            command: ["wget"],
            args: ["-qO-", "http://\(ipA)"],
            kernelPath: kernelAbs,
            artifactsDir: artifactsAbs,
            logger: log
        )
        log.info("Shim-B CreatePod 完了", metadata: [
            "assigned_ip": .string(createB.assignedIP),
            "boot_time": "\(createB.bootTime)",
        ])

        // ---- Shim-B Status 確認 ----
        log.info("Shim-B Status 確認 (container exit code を待つ)")
        var statusB: ShimV1_StatusResponse?
        var wgetExitCode: Int32 = -1
        var wgetPassed = false

        // コンテナ終了まで最大 120s ポーリング
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let s = await callStatus(socketPath: sockB, logger: log) else {
                log.warning("Shim-B Status RPC 失敗")
                continue
            }
            statusB = s
            log.debug("Shim-B status", metadata: [
                "vm_state": .string(s.vmState),
                "containers": .string("\(s.containers.map { "\($0.id):\($0.state):\($0.exitCode)" })"),
            ])
            if let c = s.containers.first, c.state == "terminated" {
                wgetExitCode = c.exitCode
                wgetPassed = (c.exitCode == 0)
                break
            }
        }

        // ---- 結果 ----
        let shimARunning = createA.bootTime > 0
        let shimBBooted  = createB.bootTime > 0

        let summary = """
        === spike-two-shim ADR-0008 実プロセス境界ゲート結果 ===
        アーキテクチャ: launchd Mach service (io.kanata.netd) + 2 独立 kanata-pod-shim プロセス
        Shim-A (nginx:alpine) PID=\(procA.processIdentifier) IP=\(createA.assignedIP)  boot=\(shimARunning ? "OK" : "NG")
        Shim-B (alpine wget)  PID=\(procB.processIdentifier) IP=\(createB.assignedIP)  boot=\(shimBBooted ? "OK" : "NG")
        wget (Pod-B→Pod-A): exit_code=\(wgetExitCode)  結果=\(wgetPassed ? "PASS" : "FAIL")
        Shim-B vm_state=\(statusB?.vmState ?? "N/A")
        Shim-B containers=\(statusB?.containers.map { "\($0.id):\($0.state):\($0.exitCode)" }.joined(separator: ",") ?? "N/A")
        ---
        ADR-0008 ゲート判定: \(wgetPassed ? "PASS — 別プロセス deserialize + 同一 L2 + wget exit 0" : "FAIL")
        """

        log.info("\(summary)")
        try summary.write(to: URL(fileURLWithPath: resultPath), atomically: true, encoding: .utf8)
        print(summary)

        if !wgetPassed {
            log.error("FAIL: wget exit_code=\(wgetExitCode)")
            throw ExitCode.failure
        }

        log.info("=== ADR-0008 ゲート: PASS ===")
    }
}

// MARK: - shim spawn

func spawnShim(
    binary: String,
    socketPath: String,
    podUID: String,
    pidFile: String?,
    logger: Logger
) throws -> Process {
    try? FileManager.default.removeItem(atPath: socketPath)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: binary)
    var args = ["--socket-path", socketPath, "--pod-uid", podUID]
    if let pidFile { args += ["--pid-file", pidFile] }
    proc.arguments = args

    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.standardError
    try proc.run()
    objc_setAssociatedObject(proc, &AssocKey.pipe, pipe, .OBJC_ASSOCIATION_RETAIN)
    logger.debug("shim spawned", metadata: [
        "pid": "\(proc.processIdentifier)",
        "socket": .string(socketPath),
    ])
    return proc
}

private enum AssocKey {
    nonisolated(unsafe) static var pipe = 0
}

func waitForReady(process: Process, timeout: TimeInterval, logger: Logger) async -> String? {
    guard let pipe = objc_getAssociatedObject(process, &AssocKey.pipe) as? Pipe else { return nil }
    let fh = pipe.fileHandleForReading
    let deadline = Date().addingTimeInterval(timeout)

    let stream = AsyncStream<String?> { cont in
        fh.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                cont.yield(nil); cont.finish(); return
            }
            if let text = String(data: data, encoding: .utf8),
               let line = text.components(separatedBy: "\n").first(where: { $0.hasPrefix("READY:") }) {
                handle.readabilityHandler = nil
                cont.yield(line); cont.finish()
            }
        }
        Task {
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if !process.isRunning {
                    fh.readabilityHandler = nil
                    cont.yield(nil); cont.finish(); return
                }
            }
            fh.readabilityHandler = nil
            cont.yield(nil); cont.finish()
        }
    }
    for await result in stream { return result }
    return nil
}

// MARK: - gRPC helpers

@available(macOS 26.0, *)
func callCreatePod(
    socketPath: String,
    podUID: String,
    assignedIP: String,
    image: String,
    command: [String],
    args: [String],
    kernelPath: String,
    artifactsDir: String,
    logger: Logger
) async throws -> ShimV1_CreatePodResponse {
    var req = ShimV1_CreatePodRequest()
    req.podUID = podUID
    req.podName = podUID
    req.namespace = "default"
    req.assignedIP = assignedIP
    req.netdService = "io.kanata.netd"
    req.kernelPath = kernelPath
    req.artifactsDir = artifactsDir

    var spec = ShimV1_ContainerSpec()
    spec.id = "app"
    spec.image = image
    spec.command = command
    spec.args = args
    req.containers = [spec]

    return try await withGRPCClient(
        transport: .http2NIOPosix(
            target: .unixDomainSocket(path: socketPath),
            transportSecurity: .plaintext
        )
    ) { grpcClient in
        let client = PodShim.Client(wrapping: grpcClient)
        // CreatePod は VM ブートが完了するまでブロックする (最大 5 分)
        var opts = GRPCCore.CallOptions.defaults
        opts.timeout = .seconds(300)
        return try await client.createPod(req, options: opts)
    }
}

func callStatus(socketPath: String, logger: Logger) async -> ShimV1_StatusResponse? {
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
        logger.debug("callStatus error", metadata: ["error": "\(error)"])
        return nil
    }
}
