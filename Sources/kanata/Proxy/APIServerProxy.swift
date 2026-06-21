// APIServerProxy — exec-based TCP tunnel for host → kube-apiserver
//
// 背景:
//   vmnet SHARED モードでは host 側 vmenet0 インターフェースに IP が割り当てられず、
//   host から VM サブネット宛ての POSIX TCP connect が EHOSTUNREACH になる。
//   exec 経由で VM 内の kanata-probe portforward を起動することで、
//   ホスト→VM の直接 IP 通信を回避してトンネルを確立する。
//
// 動作:
//   127.0.0.1:6443 で listen し、接続ごとに kube-apiserver VM 内で
//   `kanata-probe portforward --host 127.0.0.1 --port 6443` を exec して
//   client TCP ↔ exec stdin/stdout の双方向中継を行う。
//
// リトライ:
//   - apiserver pod が未起動の場合は pod UID 検索を繰り返す
//   - portforward が exit 1 (ECONNREFUSED) の場合は再試行する
//   - 成功判定: exec stdout に 1 バイト以上届いた = upstream に接続できた証拠

import Darwin
import Foundation
import KanataCore
import Logging

/// host → apiserver の exec-based TCP proxy。
/// `127.0.0.1:6443` で listen し、接続ごとに kube-apiserver VM 内の
/// `kanata-probe portforward` を exec して双方向中継する。
public final class APIServerProxy: Sendable {
    private let execRunner: any ExecRunner
    private let findApiserverPodUID: @Sendable () async -> String?
    private let listenPort: Int32
    private let retryCount: Int
    private let retryDelaySeconds: Double
    private let logger: Logger

    /// 全 relay I/O を高 QoS の専用レーンで走らせるためのプロセス共有ターゲットキュー。
    private static let relayTargetQueue = DispatchQueue(
        label: "io.kanata.proxy.relay.pool",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public init(
        execRunner: any ExecRunner,
        findApiserverPodUID: @escaping @Sendable () async -> String?,
        listenPort: Int32 = 6443,
        retryCount: Int = 60,
        retryDelaySeconds: Double = 2.0,
        logger: Logger
    ) {
        self.execRunner = execRunner
        self.findApiserverPodUID = findApiserverPodUID
        self.listenPort = listenPort
        self.retryCount = retryCount
        self.retryDelaySeconds = retryDelaySeconds
        self.logger = logger
    }

    /// proxy ループを起動する。Task.isCancelled を定期確認し、キャンセルで終了する。
    /// `6443` bind 失敗時は warning を出して即 return する(致命エラーにしない)。
    public func run() async {
        guard let serverFD = makeListenSocket() else { return }
        defer { Darwin.close(serverFD) }

        logger.info("APIServerProxy: listening on 127.0.0.1:\(listenPort) (exec-based tunnel)")

        while !Task.isCancelled {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    try? await Task.sleep(for: .milliseconds(20))
                    continue
                }
                if errno == EINTR { continue }
                logger.debug("APIServerProxy: accept failed", metadata: ["errno": .string("\(errno)")])
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }

            let execRunner = self.execRunner
            let findApiserverPodUID = self.findApiserverPodUID
            let retryCount = self.retryCount
            let retryDelaySeconds = self.retryDelaySeconds
            let relayLogger = self.logger
            Task.detached {
                await Self.handleConnection(
                    clientFD: clientFD,
                    execRunner: execRunner,
                    findApiserverPodUID: findApiserverPodUID,
                    retryCount: retryCount,
                    retryDelaySeconds: retryDelaySeconds,
                    logger: relayLogger
                )
            }
        }
    }

    // MARK: - Private

    /// `127.0.0.1:listenPort` で listen するソケットを作成する。
    private func makeListenSocket() -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logger.warning(
                "APIServerProxy: socket() failed",
                metadata: ["errno": .string("\(errno)")]
            )
            return nil
        }

        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        let flags = Darwin.fcntl(fd, F_GETFL)
        _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(listenPort).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 {
            logger.warning(
                "APIServerProxy: bind 127.0.0.1:\(listenPort) failed — proxy 無しで継続",
                metadata: ["errno": .string("\(errno)")]
            )
            Darwin.close(fd)
            return nil
        }

        if Darwin.listen(fd, SOMAXCONN) != 0 {
            logger.warning(
                "APIServerProxy: listen() failed",
                metadata: ["errno": .string("\(errno)")]
            )
            Darwin.close(fd)
            return nil
        }

        return fd
    }

    /// clientFD ↔ exec(kanata-probe portforward) の双方向中継を確立する。
    /// portforward が即時 exit 1 (ECONNREFUSED) なら retryCount 回リトライする。
    private static func handleConnection(
        clientFD: Int32,
        execRunner: any ExecRunner,
        findApiserverPodUID: @Sendable () async -> String?,
        retryCount: Int,
        retryDelaySeconds: Double,
        logger: Logger
    ) async {
        defer { Darwin.close(clientFD) }

        let flags = Darwin.fcntl(clientFD, F_GETFL)
        _ = Darwin.fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

        for attempt in 1...max(1, retryCount) {
            if Task.isCancelled { return }

            guard let podUID = await findApiserverPodUID() else {
                logger.debug(
                    "APIServerProxy: apiserver pod not found",
                    metadata: ["attempt": .string("\(attempt)/\(retryCount)")]
                )
                try? await Task.sleep(for: .seconds(retryDelaySeconds))
                continue
            }

            let session: any ExecSession
            do {
                guard let s = try await execRunner.startExec(
                    podUID: podUID,
                    params: ExecParams(
                        containerName: "kube-apiserver",
                        command: [
                            "/run/kanata/bin/kanata-probe",
                            "portforward",
                            "--host", "127.0.0.1",
                            "--port", "6443",
                        ],
                        tty: false,
                        stdin: true,
                        stdout: true,
                        stderr: false
                    )
                ) else {
                    logger.debug(
                        "APIServerProxy: startExec returned nil",
                        metadata: ["attempt": .string("\(attempt)/\(retryCount)")]
                    )
                    try? await Task.sleep(for: .seconds(retryDelaySeconds))
                    continue
                }
                session = s
            } catch {
                logger.debug(
                    "APIServerProxy: startExec failed",
                    metadata: [
                        "attempt": .string("\(attempt)/\(retryCount)"),
                        "error": .string("\(error)"),
                    ]
                )
                try? await Task.sleep(for: .seconds(retryDelaySeconds))
                continue
            }

            // relay: portforward が upstream に接続できた(stdout が届いた)なら true
            let connected = await relayViaExec(clientFD: clientFD, session: session)
            if connected {
                return
            }

            logger.debug(
                "APIServerProxy: portforward failed (ECONNREFUSED?)",
                metadata: ["attempt": .string("\(attempt)/\(retryCount)")]
            )
            try? await Task.sleep(for: .seconds(retryDelaySeconds))
        }

        logger.warning(
            "APIServerProxy: upstream connect 失敗 — 接続を閉じます",
            metadata: ["attempts": .string("\(retryCount)")]
        )
    }

    /// clientFD ↔ exec session の双方向中継。
    /// exec stdout に 1 バイト以上受信した (upstream に接続できた) 場合は true を返す。
    /// 各タスクは Bool を返す: exec stdout タスクは received 結果、client stdin タスクは常に false。
    private static func relayViaExec(
        clientFD: Int32,
        session: any ExecSession
    ) async -> Bool {
        let (clientStream, cont) = AsyncStream<Data>.makeStream()

        // clientFD → AsyncStream ブリッジ (DispatchSource ベース・ノンブロッキング)
        let src = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: relayTargetQueue)
        src.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(clientFD, &buf, 65536)
            if n > 0 {
                cont.yield(Data(buf[..<n]))
            } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                cont.finish()
            }
        }
        src.activate()

        // withTaskGroup(of: Bool.self): exec stdout タスクが received を返す。
        // 先に完了したタスクの結果を gotData に収め、他方をキャンセルして終了する。
        let gotData = await withTaskGroup(of: Bool.self) { group in
            // client → exec stdin (データ受信の判定には無関係 → 常に false を返す)
            group.addTask {
                for await data in clientStream {
                    await session.send(.stdin(data))
                }
                await session.send(.stdinClose)
                return false
            }

            // exec stdout → client (upstream から 1 バイトでも届いたら true を返す)
            group.addTask {
                var received = false
                for await event in session.serverEvents {
                    switch event {
                    case .stdout(let data):
                        received = true
                        var offset = 0
                        while offset < data.count {
                            let written = data.withUnsafeBytes { ptr in
                                Darwin.write(
                                    clientFD,
                                    ptr.baseAddress!.advanced(by: offset),
                                    ptr.count - offset
                                )
                            }
                            if written > 0 {
                                offset += written
                            } else if written < 0
                                && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                                continue
                            } else {
                                return received
                            }
                        }
                    case .stderr:
                        break
                    case .exitCode:
                        return received
                    }
                }
                return received
            }

            // どちらか一方が終了したら他方もキャンセルして中継を閉じる
            let result = (await group.next()) ?? false
            await session.cancel()
            cont.finish()
            src.cancel()
            group.cancelAll()
            return result
        }

        return gotData
    }
}
