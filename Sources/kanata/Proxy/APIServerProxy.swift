// APIServerProxy — exec-based TCP tunnel for host → kube-apiserver
//
// Background:
//   In vmnet SHARED mode, no IP is assigned to the host-side vmenet0 interface,
//   so a POSIX TCP connect from the host to the VM subnet results in EHOSTUNREACH.
//   By launching `kanata-probe portforward` inside the VM via exec, we establish a
//   tunnel without relying on direct IP connectivity from host to VM.
//
// Operation:
//   Listens on 127.0.0.1:6443. For each connection, execs
//   `kanata-probe portforward --host 127.0.0.1 --port 6443` inside the kube-apiserver VM
//   and bidirectionally relays client TCP ↔ exec stdin/stdout.
//
// Retry:
//   - If the apiserver pod is not yet running, the pod UID lookup is retried.
//   - If portforward exits with code 1 (ECONNREFUSED), the attempt is retried.
//   - Success criterion: at least 1 byte received on exec stdout = proof of upstream connection.

import Darwin
import Foundation
import KanataCore
import Logging

/// Exec-based TCP proxy for host → apiserver.
/// Listens on `127.0.0.1:6443` and, for each connection, execs
/// `kanata-probe portforward` inside the kube-apiserver VM and relays traffic bidirectionally.
public final class APIServerProxy: Sendable {
    private let execRunner: any ExecRunner
    private let findApiserverPodUID: @Sendable () async -> String?
    private let listenPort: Int32
    private let retryCount: Int
    private let retryDelaySeconds: Double
    private let logger: Logger

    /// Process-shared target queue that runs all relay I/O on a dedicated high-QoS lane.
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

    /// Starts the proxy loop. Periodically checks Task.isCancelled and exits on cancellation.
    /// If binding to `6443` fails, a warning is logged and the function returns immediately (non-fatal).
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

    /// Creates a socket that listens on `127.0.0.1:listenPort`.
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
                "APIServerProxy: bind 127.0.0.1:\(listenPort) failed — continuing without proxy",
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

    /// Establishes a bidirectional relay between clientFD and exec (kanata-probe portforward).
    /// Retries up to retryCount times if portforward exits immediately with code 1 (ECONNREFUSED).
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

            // relay: returns true if portforward successfully connected to upstream (stdout received)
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
            "APIServerProxy: upstream connection failed — closing connection",
            metadata: ["attempts": .string("\(retryCount)")]
        )
    }

    /// Bidirectional relay between clientFD and an exec session.
    /// Returns true if at least 1 byte was received on exec stdout (proving upstream connectivity).
    /// Each task returns a Bool: the exec stdout task returns the received flag; the client stdin task always returns false.
    private static func relayViaExec(
        clientFD: Int32,
        session: any ExecSession
    ) async -> Bool {
        let (clientStream, cont) = AsyncStream<Data>.makeStream()

        // clientFD → AsyncStream bridge (DispatchSource-based, non-blocking)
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

        // withTaskGroup(of: Bool.self): the exec stdout task returns `received`.
        // Collect the result of whichever task finishes first, cancel the other, and exit.
        let gotData = await withTaskGroup(of: Bool.self) { group in
            // client → exec stdin (irrelevant to data-received detection → always returns false)
            group.addTask {
                for await data in clientStream {
                    await session.send(.stdin(data))
                }
                await session.send(.stdinClose)
                return false
            }

            // exec stdout → client (returns true if at least 1 byte is received from upstream)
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

            // When either side finishes, cancel the other and close the relay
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
