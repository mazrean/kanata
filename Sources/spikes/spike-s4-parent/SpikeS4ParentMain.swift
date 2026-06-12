// spike-s4-parent: シムプロセス生存性検証 — parent 側 (S4)
//
// 検証シナリオ:
//   T1: spawn → READY 確認 → Status RPC (疎通確認)
//   T2: StopVM RPC → shim が自発的に終了 → Status RPC が失敗することを確認
//   T3: shim を SIGKILL → Status RPC が失敗することを確認
//   T4: parent clean exit 後も shim が生存 → 新 parent が再接続して boot タイム同一確認
//   T5: parent SIGKILL 後も shim が生存 → 新 parent が再接続して boot タイム同一確認
//   T6: orphan (stale socket + pidfile) を新 parent が検出して掃除できる
//
// T4/T5 は「spawn-detached → parent 終了 → verify-survival」の 2 プロセス構成で実現する。
// Makefile の spike-s4 ターゲットが全シナリオを orchestrate する。
//
// S1 教訓: 結果はプロセス kill 実験の前にファイルへ flush する。

import ArgumentParser
import Darwin
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging

// MARK: - Entry point

@main
@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct SpikeS4Parent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-s4-parent",
        abstract: "S4 spike: orchestrate spike-s4-shim and verify gRPC liveness",
        subcommands: [RunAll.self, SpawnDetached.self, VerifySurvival.self]
    )
}

// MARK: - RunAll: T1/T2/T3/T6

@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct RunAll: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run T1/T2/T3/T6 (shim lifecycle tests, single process)"
    )

    @Option(name: .long, help: "Path to spike-s4-shim binary")
    var shimBinary: String = defaultShimPath()

    @Option(name: .long, help: "Directory for result log and sockets")
    var artifactsDir: String = ".artifacts/logs"

    @Option(name: .long, help: "Artifacts directory passed to shim (kernel/, images/, rootfs/)")
    var shimArtifactsDir: String = ".artifacts"

    func run() async throws {
        LoggingSystem.bootstrap(StreamLogHandler.standardError)
        var logger = Logger(label: "spike.s4.parent")
        logger.logLevel = .debug

        let fm = FileManager.default
        try fm.createDirectory(atPath: artifactsDir, withIntermediateDirectories: true)
        let logPath = "\(artifactsDir)/s4-results.log"
        fm.createFile(atPath: logPath, contents: nil)
        guard let fh = FileHandle(forWritingAtPath: logPath) else {
            throw RuntimeError("cannot open log: \(logPath)")
        }

        func log(_ line: String) {
            logger.info("\(line)")
            fh.write((line + "\n").data(using: .utf8)!)
        }

        log("=== S4 spike-s4-parent run ===")
        var results: [(label: String, pass: Bool, detail: String)] = []

        // ---- T1: spawn + Status RPC ----
        log("--- T1: spawn + Status RPC ---")
        let sock1 = "\(artifactsDir)/s4-t1.sock"
        let pid1 = "\(artifactsDir)/s4-t1.pid"
        let shim1 = try spawnShim(binary: shimBinary, socketPath: sock1, podUID: "uid-t1", artifactsDir: shimArtifactsDir, pidFile: pid1, logger: logger)
        defer { shim1.terminate(); shim1.waitUntilExit() }
        let t1ReadyLine = await waitForReady(process: shim1, timeout: 30.0, logger: logger)
        if t1ReadyLine != nil {
            let st = await callStatus(socketPath: sock1, logger: logger)
            let pass = st != nil && st!.vmState == "running" && st!.bootTime > 0
            results.append(("T1: spawn+Status", pass,
                st.map { "vmState=\($0.vmState) bootTime=\($0.bootTime) podUID=\($0.podUID)" } ?? "nil"))
            log("T1: \(pass ? "PASS" : "FAIL") \(results.last!.detail)")
        } else {
            results.append(("T1: spawn+Status", false, "shim not ready"))
            log("T1 FAIL: shim not ready")
        }
        for r in results { log("[result] \(r.pass ? "PASS" : "FAIL") \(r.label): \(r.detail)") }

        // ---- T2: StopVM → Status fails ----
        log("--- T2: StopVM → Status fails ---")
        let sock2 = "\(artifactsDir)/s4-t2.sock"
        let shim2 = try spawnShim(binary: shimBinary, socketPath: sock2, podUID: "uid-t2", artifactsDir: shimArtifactsDir, pidFile: nil, logger: logger)
        defer { shim2.terminate(); shim2.waitUntilExit() }
        let t2Ready = await waitForReady(process: shim2, timeout: 30.0, logger: logger)
        if t2Ready != nil {
            let stopped = await callStopVM(socketPath: sock2, logger: logger)
            log("T2 StopVM: \(stopped ? "ok" : "error")")
            try? await Task.sleep(nanoseconds: 500_000_000)
            let after = await callStatus(socketPath: sock2, logger: logger)
            let pass = after == nil
            results.append(("T2: StopVM→Status fails", pass,
                "after stop: \(after == nil ? "nil (expected)" : "got response (unexpected)")"))
            log("T2: \(pass ? "PASS" : "FAIL") \(results.last!.detail)")
        } else {
            results.append(("T2: StopVM→Status fails", false, "shim not ready"))
        }

        // ---- T3: shim SIGKILL → Status fails ----
        log("--- T3: shim SIGKILL → Status fails ---")
        let sock3 = "\(artifactsDir)/s4-t3.sock"
        let shim3 = try spawnShim(binary: shimBinary, socketPath: sock3, podUID: "uid-t3", artifactsDir: shimArtifactsDir, pidFile: nil, logger: logger)
        let t3Ready = await waitForReady(process: shim3, timeout: 30.0, logger: logger)
        if t3Ready != nil {
            let before = await callStatus(socketPath: sock3, logger: logger)
            log("T3 Status before kill: \(before.map { "vmState=\($0.vmState)" } ?? "nil")")
            results.append(("T3 pre-kill Status", before != nil, before.map { "vmState=\($0.vmState)" } ?? "nil"))
            for r in results { log("[result] \(r.pass ? "PASS" : "FAIL") \(r.label): \(r.detail)") }
            log("T3: kill -9 shim PID=\(shim3.processIdentifier)")
            kill(shim3.processIdentifier, SIGKILL)
            shim3.waitUntilExit()
            log("T3 shim exit=\(shim3.terminationStatus)")
            try? await Task.sleep(nanoseconds: 300_000_000)
            let after = await callStatus(socketPath: sock3, logger: logger)
            let pass = after == nil
            results.append(("T3: SIGKILL→Status fails", pass,
                "after kill: \(after == nil ? "nil (expected)" : "got response (unexpected)")"))
            log("T3: \(pass ? "PASS" : "FAIL")")
        } else {
            results.append(("T3: SIGKILL→Status fails", false, "shim not ready"))
        }

        // ---- T6: orphan cleanup ----
        // Scenario: stale socket + pidfile exist (shim is dead), new parent must clean up.
        log("--- T6: orphan cleanup ---")
        let sock6 = "\(artifactsDir)/s4-t6.sock"
        let pid6 = "\(artifactsDir)/s4-t6.pid"
        // Create a shim, then kill it (leaving stale socket + pidfile)
        let shim6 = try spawnShim(binary: shimBinary, socketPath: sock6, podUID: "uid-t6-orphan", artifactsDir: shimArtifactsDir, pidFile: pid6, logger: logger)
        let t6Ready = await waitForReady(process: shim6, timeout: 30.0, logger: logger)
        if t6Ready != nil {
            log("T6: orphan shim running PID=\(shim6.processIdentifier), killing it")
            for r in results { log("[result] \(r.pass ? "PASS" : "FAIL") \(r.label): \(r.detail)") }
            kill(shim6.processIdentifier, SIGKILL)
            shim6.waitUntilExit()
            // Now stale socket and pidfile exist
            let staleSocketExists = FileManager.default.fileExists(atPath: sock6)
            let stalePidExists = FileManager.default.fileExists(atPath: pid6)
            log("T6 stale socket exists: \(staleSocketExists), stale pid exists: \(stalePidExists)")
            // New parent reads pidfile, checks process is dead, cleans up
            let (cleanedSocket, cleanedPid) = cleanupOrphan(socketPath: sock6, pidFile: pid6, logger: logger)
            log("T6 cleaned socket: \(cleanedSocket), cleaned pid: \(cleanedPid)")
            // Respawn on same socket path
            let shim6b = try spawnShim(binary: shimBinary, socketPath: sock6, podUID: "uid-t6-new", artifactsDir: shimArtifactsDir, pidFile: pid6, logger: logger)
            defer { shim6b.terminate(); shim6b.waitUntilExit() }
            let t6bReady = await waitForReady(process: shim6b, timeout: 30.0, logger: logger)
            let newStatus = t6bReady != nil ? await callStatus(socketPath: sock6, logger: logger) : nil
            let pass = cleanedSocket && cleanedPid && t6bReady != nil && newStatus?.podUID == "uid-t6-new"
            results.append(("T6: orphan cleanup+respawn", pass,
                "cleaned=\(cleanedSocket&&cleanedPid) respawn=\(t6bReady) newUID=\(newStatus?.podUID ?? "nil")"))
            log("T6: \(pass ? "PASS" : "FAIL") \(results.last!.detail)")
        } else {
            results.append(("T6: orphan cleanup+respawn", false, "orphan shim not ready"))
        }

        // ---- Final results ----
        log("")
        log("=== S4 run Results ===")
        var allPass = true
        for r in results {
            log("[\(r.pass ? "PASS" : "FAIL")] \(r.label): \(r.detail)")
            if !r.pass { allPass = false }
        }
        log("=== S4 run \(allPass ? "ALL PASS" : "SOME FAIL") ===")
        log("log: \(logPath)")
        fh.closeFile()
        Darwin.exit(allPass ? 0 : 1)
    }
}

// MARK: - SpawnDetached: spawn shim and immediately exit (for T4/T5)

@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct SpawnDetached: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spawn-detached",
        abstract: "Spawn shim (setsid-detached) and exit immediately — for T4/T5"
    )

    @Option(name: .long, help: "Path to spike-s4-shim binary")
    var shimBinary: String = defaultShimPath()

    @Option(name: .long, help: "Unix domain socket path for shim")
    var socketPath: String

    @Option(name: .long, help: "Pod UID")
    var podUID: String

    @Option(name: .long, help: "PID file path")
    var pidFile: String

    @Option(name: .long, help: "Boot time file path (written after READY)")
    var bootTimeFile: String

    @Option(name: .long, help: "VM IP file path (written after READY; for verify-survival ping)")
    var vmIPFile: String?

    @Option(name: .long, help: "Artifacts directory (kernel/, images/, rootfs/)")
    var artifactsDir: String = ".artifacts"

    @Option(name: .long, help: "Seconds to sleep after writing boot-time-file before exiting (for T5 SIGKILL window)")
    var lingerSeconds: Int = 0

    func run() async throws {
        LoggingSystem.bootstrap(StreamLogHandler.standardError)
        var logger = Logger(label: "spike.s4.spawn-detached")

        logger.info("spawn-detached: launching shim", metadata: [
            "socket": .string(socketPath),
            "pid_file": .string(pidFile),
        ])
        let shim = try spawnShim(
            binary: shimBinary,
            socketPath: socketPath,
            podUID: podUID,
            artifactsDir: artifactsDir,
            pidFile: pidFile,
            logger: logger
        )
        // VM boot takes time — use 120 s timeout
        let readyLine = await waitForReady(process: shim, timeout: 120.0, logger: logger)
        guard let readyLine else {
            logger.error("shim did not become ready")
            Darwin.exit(1)
        }
        logger.info("shim ready", metadata: ["ready_line": .string(readyLine)])

        // Extract VM IP from READY line and write to vmIPFile
        if let vmIPFile, let vmIP = vmIPFromReadyLine(readyLine) {
            try "\(vmIP)\n".write(toFile: vmIPFile, atomically: true, encoding: .utf8)
            logger.info("wrote VM IP", metadata: ["ip": .string(vmIP), "path": .string(vmIPFile)])
        }

        // Query Status RPC to get VM boot time
        guard let st = await callStatus(socketPath: socketPath, logger: logger) else {
            logger.error("Status RPC failed after ready")
            Darwin.exit(1)
        }
        // Write boot time for verify-survival to compare
        try "\(st.bootTime)\n".write(toFile: bootTimeFile, atomically: true, encoding: .utf8)
        logger.info("spawn-detached done", metadata: [
            "shim_pid": .string("\(shim.processIdentifier)"),
            "boot_time": .string("\(st.bootTime)"),
            "vm_state": .string(st.vmState),
        ])
        // Linger so that a SIGKILL from the Makefile can actually arrive (T5)
        if lingerSeconds > 0 {
            logger.info("lingering \(lingerSeconds)s before exit (T5 SIGKILL window)")
            try? await Task.sleep(nanoseconds: UInt64(lingerSeconds) * 1_000_000_000)
        }
        // Exit without terminating the shim — the shim is now detached (setsid)
        Darwin.exit(0)
    }
}

// MARK: - VerifySurvival: check shim survived parent death (for T4/T5)

@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct VerifySurvival: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "verify-survival",
        abstract: "Verify shim survived parent death — for T4/T5"
    )

    @Option(name: .long, help: "Unix domain socket path for shim")
    var socketPath: String

    @Option(name: .long, help: "PID file written by shim")
    var pidFile: String

    @Option(name: .long, help: "Boot time file written by spawn-detached")
    var bootTimeFile: String

    @Option(name: .long, help: "VM IP file written by spawn-detached (for ping/curl check)")
    var vmIPFile: String?

    @Option(name: .long, help: "Label for this test (e.g. T4 or T5)")
    var label: String = "Tx"

    @Option(name: .long, help: "Directory for result log")
    var artifactsDir: String = ".artifacts/logs"

    func run() async throws {
        LoggingSystem.bootstrap(StreamLogHandler.standardError)
        var logger = Logger(label: "spike.s4.verify-survival")

        logger.info("verify-survival start", metadata: ["label": .string(label)])

        var pass = true
        var details: [String] = []

        // 1. Read expected boot time
        guard let bootTimeStr = try? String(contentsOfFile: bootTimeFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let expectedBootTime = Int64(bootTimeStr) else {
            logger.error("cannot read boot-time-file: \(bootTimeFile)")
            Darwin.exit(1)
        }
        logger.info("expected boot time: \(expectedBootTime)")

        // 2. Read PID and check process is still alive
        guard let pidStr = try? String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let shimPID = Int32(pidStr) else {
            logger.error("cannot read pid-file: \(pidFile)")
            Darwin.exit(1)
        }
        let alive = kill(shimPID, 0) == 0  // signal 0 = check existence
        details.append("shim PID=\(shimPID) alive=\(alive)")
        if !alive { pass = false }
        logger.info("shim liveness: \(alive) (PID=\(shimPID))")

        // 3. Status RPC → vmState=running (live query to the running VZVirtualMachine)
        let st = await callStatus(socketPath: socketPath, logger: logger)
        let grpcOk = st != nil && st!.vmState == "running"
        details.append("gRPC Status=\(grpcOk ? "ok" : "fail") vmState=\(st?.vmState ?? "nil")")
        if !grpcOk { pass = false }

        // 4. Boot time must match (same VM instance, not restarted)
        if let st {
            let bootMatch = st.bootTime == expectedBootTime
            details.append("bootTime match=\(bootMatch) got=\(st.bootTime) expected=\(expectedBootTime)")
            if !bootMatch { pass = false }
            logger.info("boot time match: \(bootMatch) (\(st.bootTime) == \(expectedBootTime))")
        } else {
            details.append("bootTime: N/A (no Status response)")
        }

        // 5. Network reachability: ping the VM IP (strongest evidence — VM is still running)
        if let vmIPFile,
           let vmIPStr = try? String(contentsOfFile: vmIPFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !vmIPStr.isEmpty
        {
            logger.info("ping VM IP: \(vmIPStr)")
            let pingResult = runPing(vmIP: vmIPStr, logger: logger)
            details.append("ping \(vmIPStr)=\(pingResult ? "ok" : "fail")")
            if !pingResult { pass = false }
        }

        let summary = "[\(pass ? "PASS" : "FAIL")] \(label): \(details.joined(separator: " | "))"
        logger.info("\(summary)")

        // Append to run log if present
        let logPath = "\(artifactsDir)/s4-results.log"
        if let fh = FileHandle(forWritingAtPath: logPath) {
            fh.seekToEndOfFile()
            fh.write((summary + "\n").data(using: .utf8)!)
            fh.closeFile()
        }

        Darwin.exit(pass ? 0 : 1)
    }
}

/// Ping a VM IP with a short timeout. Returns true if ping succeeds.
func runPing(vmIP: String, logger: Logger) -> Bool {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/sbin/ping")
    // -c 3: send 3 packets, -W 2000: wait 2s for reply, -q: quiet
    proc.arguments = ["-c", "3", "-W", "2000", "-q", vmIP]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        logger.info("ping exit=\(proc.terminationStatus)")
        return proc.terminationStatus == 0
    } catch {
        logger.warning("ping error: \(error)")
        return false
    }
}

// MARK: - Helpers

struct RuntimeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func defaultShimPath() -> String {
    var sysInfo = utsname()
    uname(&sysInfo)
    let arch = withUnsafeBytes(of: &sysInfo.machine) { ptr in
        String(cString: ptr.baseAddress!.assumingMemoryBound(to: CChar.self))
    }
    return ".build/\(arch)-apple-macosx/release/spike-s4-shim"
}

func spawnShim(
    binary: String,
    socketPath: String,
    podUID: String,
    artifactsDir: String,
    pidFile: String?,
    logger: Logger
) throws -> Process {
    try? FileManager.default.removeItem(atPath: socketPath)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: binary)
    var args = [
        "--socket-path", socketPath,
        "--pod-uid", podUID,
        "--artifacts-dir", artifactsDir,
    ]
    if let pidFile { args += ["--pid-file", pidFile] }
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.standardError
    try proc.run()
    objc_setAssociatedObject(proc, &AssocKey.pipe, pipe, .OBJC_ASSOCIATION_RETAIN)
    logger.debug("spawned shim", metadata: [
        "pid": .string("\(proc.processIdentifier)"),
        "socket": .string(socketPath),
    ])
    return proc
}

private enum AssocKey {
    nonisolated(unsafe) static var pipe = 0
}

/// Wait for shim to print "READY:…" on stdout.
/// Returns the READY line string on success, nil on timeout or process exit.
func waitForReady(process: Process, timeout: TimeInterval, logger: Logger) async -> String? {
    guard let pipe = objc_getAssociatedObject(process, &AssocKey.pipe) as? Pipe else {
        return nil
    }
    let fh = pipe.fileHandleForReading
    let deadline = Date().addingTimeInterval(timeout)
    fh.readabilityHandler = nil

    let stream = AsyncStream<String?> { continuation in
        fh.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                continuation.yield(nil)
                continuation.finish()
                return
            }
            if let text = String(data: data, encoding: .utf8),
               let line = text.components(separatedBy: "\n").first(where: { $0.hasPrefix("READY:") }) {
                handle.readabilityHandler = nil
                continuation.yield(line)
                continuation.finish()
            }
        }
        Task {
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if !process.isRunning {
                    fh.readabilityHandler = nil
                    continuation.yield(nil)
                    continuation.finish()
                    return
                }
            }
            fh.readabilityHandler = nil
            continuation.yield(nil)
            continuation.finish()
        }
    }

    for await result in stream { return result }
    return nil
}

/// Parse VM IP from READY line: "READY:<socketPath>:<vmIP>"
func vmIPFromReadyLine(_ line: String) -> String? {
    let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    return String(parts[2])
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
        logger.debug("callStatus error: \(error)")
        return nil
    }
}

func callStopVM(socketPath: String, logger: Logger) async -> Bool {
    do {
        var req = ShimV1_StopPodRequest()
        req.gracePeriodSeconds = 5
        _ = try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)
            return try await client.stopPod(req)
        }
        return true
    } catch {
        logger.debug("callStopVM error: \(error)")
        return false
    }
}

/// Check if orphan shim exists (dead process with stale socket/pid) and clean up.
/// Returns (socketCleaned, pidCleaned).
func cleanupOrphan(socketPath: String, pidFile: String, logger: Logger) -> (Bool, Bool) {
    var socketCleaned = false
    var pidCleaned = false
    // Check pid
    if let pidStr = try? String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
       let pid = Int32(pidStr)
    {
        let alive = kill(pid, 0) == 0
        logger.info("orphan check: PID=\(pid) alive=\(alive)")
        if !alive {
            try? FileManager.default.removeItem(atPath: pidFile)
            pidCleaned = true
            try? FileManager.default.removeItem(atPath: socketPath)
            socketCleaned = true
        }
    }
    return (socketCleaned, pidCleaned)
}
