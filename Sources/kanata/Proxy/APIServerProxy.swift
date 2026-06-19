// APIServerProxy — host 側 TCP proxy
//
// 役割:
//   127.0.0.1:6443 で listen し、接続ごとに <apiserverIP>:6443 へ raw TCP 双方向中継する。
//   TLS は終端しない passthrough。kanata 終了時に Task キャンセルで自動停止。
//
// 実装方針:
//   NIO 依存を増やさず Darwin POSIX socket + DispatchSource で実装する。
//   bidirectional copy は DispatchQueue + DispatchSourceRead で駆動し、
//   書き込みブロック時は EAGAIN をループで吸収する(データ量が小さいため十分)。
//
// エラー方針:
//   - 6443 bind 失敗 → warning ログのみで継続(致命にしない)
//   - 個々の接続エラー → debug ログのみで継続
//   - apiserverIP への connect 失敗 → 最大 retryCount 回リトライして諦める

import Darwin
import Foundation
import Logging
import Synchronization

/// host → apiserver の TCP proxy。`127.0.0.1:6443` で listen し接続ごとに `apiserverIP:6443` へ中継する。
///
/// 使い方:
/// ```swift
/// let proxy = APIServerProxy(apiserverIP: "192.168.100.2", logger: logger)
/// Task { await proxy.run() }  // キャンセルで停止
/// ```
public final class APIServerProxy: Sendable {
    private let apiserverIP: String
    private let listenPort: Int32
    private let apiserverPort: Int32
    private let retryCount: Int
    private let retryDelaySeconds: Double
    private let logger: Logger

    public init(
        apiserverIP: String,
        listenPort: Int32 = 6443,
        apiserverPort: Int32 = 6443,
        retryCount: Int = 30,
        retryDelaySeconds: Double = 2.0,
        logger: Logger
    ) {
        self.apiserverIP = apiserverIP
        self.listenPort = listenPort
        self.apiserverPort = apiserverPort
        self.retryCount = retryCount
        self.retryDelaySeconds = retryDelaySeconds
        self.logger = logger
    }

    /// proxy ループを起動する。Task.isCancelled を定期確認し、キャンセルで終了する。
    /// `6443` bind 失敗時は warning を出して即 return する(致命エラーにしない)。
    public func run() async {
        guard let serverFD = makeListenSocket() else { return }
        defer { Darwin.close(serverFD) }

        logger.info(
            "APIServerProxy: listening on 127.0.0.1:\(listenPort) → \(apiserverIP):\(apiserverPort)"
        )

        while !Task.isCancelled {
            // accept(2) をノンブロッキングで試みる。EAGAIN なら少し待ってリトライ。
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

            // 新接続ごとに detached Task で中継する。kanata 終了時は Task group キャンセルで回収される。
            let apiserverIP = self.apiserverIP
            let apiserverPort = self.apiserverPort
            let retryCount = self.retryCount
            let retryDelaySeconds = self.retryDelaySeconds
            let relayLogger = self.logger
            Task.detached {
                await Self.handleConnection(
                    clientFD: clientFD,
                    apiserverIP: apiserverIP,
                    apiserverPort: apiserverPort,
                    retryCount: retryCount,
                    retryDelaySeconds: retryDelaySeconds,
                    logger: relayLogger
                )
            }
        }
    }

    // MARK: - Private

    /// `127.0.0.1:listenPort` で listen するソケットを作成する。
    /// bind 失敗時は warning を出して nil を返す。
    private func makeListenSocket() -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logger.warning(
                "APIServerProxy: socket() failed",
                metadata: ["errno": .string("\(errno)")]
            )
            return nil
        }

        // SO_REUSEADDR: kanata 再起動時の TIME_WAIT 残留を回避する
        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        // ノンブロッキング設定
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

    /// `apiserverIP:apiserverPort` への接続ソケットを作成する。
    /// 失敗時は `retryCount` 回リトライし、それでも失敗なら nil を返す。
    private static func connectToApiserver(
        apiserverIP: String,
        apiserverPort: Int32,
        retryCount: Int,
        retryDelaySeconds: Double,
        logger: Logger
    ) async -> Int32? {
        for attempt in 1...max(1, retryCount) {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                logger.debug("APIServerProxy: upstream socket() failed")
                return nil
            }

            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(apiserverPort).bigEndian
            addr.sin_addr.s_addr = inet_addr(apiserverIP)

            let result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 {
                return fd
            }
            Darwin.close(fd)

            if attempt < retryCount {
                logger.debug(
                    "APIServerProxy: upstream connect failed, retry \(attempt)/\(retryCount)",
                    metadata: ["errno": .string("\(errno)")]
                )
                try? await Task.sleep(for: .seconds(retryDelaySeconds))
            } else {
                logger.warning(
                    "APIServerProxy: upstream connect 失敗 — 接続を閉じます",
                    metadata: ["apiserverIP": .string(apiserverIP), "attempts": .string("\(retryCount)")]
                )
            }
        }
        return nil
    }

    /// `clientFD` ↔ `apiserverFD` の raw TCP 双方向中継。
    /// どちらかが EOF/エラーになったら両側を閉じる。
    private static func handleConnection(
        clientFD: Int32,
        apiserverIP: String,
        apiserverPort: Int32,
        retryCount: Int,
        retryDelaySeconds: Double,
        logger: Logger
    ) async {
        guard let upstreamFD = await connectToApiserver(
            apiserverIP: apiserverIP,
            apiserverPort: apiserverPort,
            retryCount: retryCount,
            retryDelaySeconds: retryDelaySeconds,
            logger: logger
        ) else {
            Darwin.close(clientFD)
            return
        }

        // DispatchSource ベースの bidirectional relay
        await relay(fd1: clientFD, fd2: upstreamFD, logger: logger)
    }

    /// fd1 ↔ fd2 を双方向に中継し、どちらか一方が EOF/エラーになったら終了する。
    private static func relay(fd1: Int32, fd2: Int32, logger: Logger) async {
        // 両 fd をノンブロッキングに設定
        for fd in [fd1, fd2] {
            let flags = Darwin.fcntl(fd, F_GETFL)
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "io.kanata.proxy.relay")
            let finished = Mutex(false)

            func closeAll() {
                let alreadyDone = finished.withLock { val -> Bool in
                    if val { return true }
                    val = true
                    return false
                }
                if alreadyDone { return }
                Darwin.shutdown(fd1, SHUT_RDWR)
                Darwin.shutdown(fd2, SHUT_RDWR)
                Darwin.close(fd1)
                Darwin.close(fd2)
                cont.resume()
            }

            // bufSize は page size 相当
            let bufSize = 4096

            // fd1 → fd2 方向
            let src1 = DispatchSource.makeReadSource(fileDescriptor: fd1, queue: queue)
            src1.setEventHandler {
                var buf = [UInt8](repeating: 0, count: bufSize)
                let n = buf.withUnsafeMutableBytes { Darwin.read(fd1, $0.baseAddress!, bufSize) }
                if n <= 0 {
                    closeAll()
                    return
                }
                // EAGAIN ループで書き込む
                var offset = 0
                while offset < n {
                    let nw = buf.withUnsafeBytes { Darwin.write(fd2, $0.baseAddress!.advanced(by: offset), n - offset) }
                    if nw > 0 {
                        offset += nw
                    } else if nw < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                        continue
                    } else {
                        closeAll()
                        return
                    }
                }
            }
            src1.setCancelHandler { closeAll() }

            // fd2 → fd1 方向
            let src2 = DispatchSource.makeReadSource(fileDescriptor: fd2, queue: queue)
            src2.setEventHandler {
                var buf = [UInt8](repeating: 0, count: bufSize)
                let n = buf.withUnsafeMutableBytes { Darwin.read(fd2, $0.baseAddress!, bufSize) }
                if n <= 0 {
                    closeAll()
                    return
                }
                var offset = 0
                while offset < n {
                    let nw = buf.withUnsafeBytes { Darwin.write(fd1, $0.baseAddress!.advanced(by: offset), n - offset) }
                    if nw > 0 {
                        offset += nw
                    } else if nw < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                        continue
                    } else {
                        closeAll()
                        return
                    }
                }
            }
            src2.setCancelHandler { closeAll() }

            src1.activate()
            src2.activate()
        }
    }
}
