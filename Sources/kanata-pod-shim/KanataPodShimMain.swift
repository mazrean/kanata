// kanata-pod-shim — 単一 Pod VM のスーパバイザプロセス (薄い main)
//
// 実体は PodHost.PodShimService。この実行ファイルはそれを gRPC UDS サーバーで包むだけ。
// (M23 Stage A: VM 起動核を PodHost ライブラリへ抽出し、後方互換のため shim プロセスを温存)
//
// 起動フロー:
//   1. setsid() でセッション分離
//   2. CreatePod RPC を待機 (gRPC UDS サーバー)
//   3. CreatePod 受信: netd XPC → blob → NATNetworkInterface → LinuxPod ブート
//   4. READY:<socketPath>: を stdout に出力
//   5. Status / StopPod / Statistics / Exec RPC を提供
//   6. SIGTERM → graceful shutdown

import ArgumentParser
import Darwin
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import PodHost

@main
@available(macOS 26.0, *)
struct KanataPodShim: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata-pod-shim",
        abstract: "Pod VM supervisor: gRPC UDS server implementing CreatePod/Status/StopPod"
    )

    @Option(help: "Unix domain socket path to listen on")
    var socketPath: String

    @Option(help: "Pod UID this shim manages")
    var podUID: String

    @Option(help: "PID file path (optional)")
    var pidFile: String?

    mutating func run() async throws {
        let logger = makeLogger(label: "kanata.shim")

        let sid = setsid()
        logger.info("kanata-pod-shim starting", metadata: [
            "pid": "\(getpid())",
            "sid": "\(sid)",
            "socket": .string(socketPath),
            "pod_uid": .string(podUID),
        ])

        try? FileManager.default.removeItem(atPath: socketPath)

        if let pidFile {
            try "\(getpid())\n".write(toFile: pidFile, atomically: true, encoding: .utf8)
            logger.debug("pid file written", metadata: ["path": .string(pidFile)])
        }

        // shim プロセスでは netd 経路 (request.netdService) を使う。注入経路は使わない。
        let shimService = PodShimService(podUID: podUID, socketPath: socketPath, logger: logger)

        let server = GRPCServer(
            transport: .http2NIOPosix(
                address: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            ),
            services: [shimService]
        )

        // SIGTERM を Swift Concurrency で扱う
        let termTask = Task {
            var sig = sigset_t()
            sigemptyset(&sig)
            sigaddset(&sig, SIGTERM)
            pthread_sigmask(SIG_BLOCK, &sig, nil)
            var received: Int32 = 0
            sigwait(&sig, &received)
            logger.info("SIGTERM received — requesting graceful stop")
            await shimService.requestStop(gracePeriodSeconds: 30)
        }
        defer { termTask.cancel() }

        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { try await server.serve() }
            if let address = try await server.listeningAddress {
                logger.info("shim listening", metadata: ["address": "\(address)"])
                // READY ライン: kanata がここを読んで接続する
                print("READY:\(socketPath):", terminator: "\n")
                fflush(stdout)
            }
        }
    }
}
