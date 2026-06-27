// APIServerProxy — persistent multiplexed tunnel for host → kube-apiserver
//
// Background:
//   In vmnet SHARED mode, no IP is assigned to the host-side vmenet0 interface,
//   so a POSIX TCP connect from the host to the VM subnet results in EHOSTUNREACH.
//   By launching `kanata-probe tcp-proxy` inside the VM via a single persistent exec
//   session and multiplexing all connections over it, we avoid both direct-IP
//   routing issues and the per-connection exec overhead that saturated vminitd.
//
// Operation:
//   Listens on 127.0.0.1:6443. A single `kanata-probe tcp-proxy --upstream 127.0.0.1:6443`
//   exec session is maintained by TunnelManager. For each incoming TCP connection,
//   a new MuxStream is opened on the shared MuxSession, and traffic is relayed
//   bidirectionally between the client socket and the multiplexed stream.
//
// Reconnection:
//   TunnelManager runs a persistent loop that reconnects with exponential backoff
//   whenever the tunnel process exits or fails to start.

import Darwin
import Foundation
import KanataCore
import Logging

/// Mux-based TCP proxy for host → apiserver.
/// Listens on `127.0.0.1:6443` and, for each connection, opens a new
/// `MuxStream` on the single persistent `kanata-probe tcp-proxy` session.
@available(macOS 26.0, *)
public final class APIServerProxy: Sendable {
    private let execRunner: any ExecRunner
    private let findApiserverPodUID: @Sendable () async -> String?
    private let listenPort: Int32
    private let logger: Logger

    /// Process-shared target queue that runs all relay I/O on a dedicated high-QoS lane.
    private static let relayTargetQueue = DispatchQueue(
        label: "io.kanata.proxy.relay.pool",
        qos: .userInitiated,
        attributes: .concurrent
    )

    // MARK: - Concurrency gate

    /// Maximum number of simultaneous handleConnection tasks.
    /// Prevents unbounded Task.detached spawning from exhausting fds on burst traffic.
    private static let maxConcurrentConnections = 64

    /// Semaphore-backed gate: suspends the accept loop until a slot frees rather than dropping.
    /// Dropping (RST) is worse than backpressure for kubectl clients, which do not retry RSTs.
    private final class ConnectionGate: @unchecked Sendable {
        private let semaphore: DispatchSemaphore

        init(limit: Int) {
            self.semaphore = DispatchSemaphore(value: limit)
        }

        /// Suspends until a slot is available, then acquires it.
        func acquire() async {
            let sem = semaphore
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    sem.wait()
                    cont.resume()
                }
            }
        }

        /// Releases a slot synchronously. Safe to call from a `defer` block.
        func release() {
            semaphore.signal()
        }
    }

    private let connectionGate = ConnectionGate(limit: maxConcurrentConnections)
    private let tunnelManager: TunnelManager

    public init(
        execRunner: any ExecRunner,
        findApiserverPodUID: @escaping @Sendable () async -> String?,
        listenPort: Int32 = 6443,
        logger: Logger
    ) {
        self.execRunner = execRunner
        self.findApiserverPodUID = findApiserverPodUID
        self.listenPort = listenPort
        self.logger = logger
        self.tunnelManager = TunnelManager(
            execRunner: execRunner,
            findApiserverPodUID: findApiserverPodUID,
            logger: logger
        )
    }

    /// Starts the proxy loop. Periodically checks Task.isCancelled and exits on cancellation.
    /// If binding to `listenPort` fails, a warning is logged and the function returns immediately.
    public func run() async {
        guard let serverFD = makeListenSocket() else { return }
        defer { Darwin.close(serverFD) }

        logger.info("APIServerProxy: listening on 127.0.0.1:\(listenPort) (persistent mux tunnel)")

        // Start the tunnel manager in the background.
        let mgr = tunnelManager
        Task { await mgr.runTunnelLoop() }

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

            await connectionGate.acquire()

            let tunnel = self.tunnelManager
            let relayLogger = self.logger
            let gate = self.connectionGate
            Task.detached {
                await Self.handleConnection(
                    clientFD: clientFD,
                    tunnelManager: tunnel,
                    gate: gate,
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

    /// Handles a single incoming TCP connection by opening a MuxStream on the
    /// shared tunnel and relaying traffic bidirectionally.
    ///
    /// Waits up to 120 seconds for the tunnel to become available before giving up.
    /// `gate` must have been acquired by the caller (run()); released via defer on all exits.
    private static func handleConnection(
        clientFD: Int32,
        tunnelManager: TunnelManager,
        gate: ConnectionGate,
        logger: Logger
    ) async {
        defer { gate.release() }
        defer { Darwin.close(clientFD) }

        let flags = Darwin.fcntl(clientFD, F_GETFL)
        _ = Darwin.fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

        // Wait for a live MuxSession (up to 120 s, polling every 2 s).
        // Capture BOTH the session and the stream together so cleanup uses the exact session
        // that opened the stream — not currentSession(), which may return a different session
        // after a reconnect (stream IDs restart at 1 on reconnect).
        var stream: MuxStream?
        var openedSession: MuxSession?
        for _ in 1...60 {
            if Task.isCancelled { return }
            if let session = await tunnelManager.currentSession(),
                let openedStream = await session.openStream()
            {
                openedSession = session
                stream = openedStream
                break
            }
            try? await Task.sleep(for: .seconds(2))
        }

        guard let stream, let openedSession else {
            logger.warning("APIServerProxy: tunnel not available after 120s — closing connection")
            return
        }

        // Relay clientFD ↔ MuxStream bidirectionally.
        await relayViaMux(clientFD: clientFD, stream: stream, logger: logger)

        // Ensure the stream is cleaned up regardless of which side triggered termination.
        // closeStream sends FIN (if not already sent) and removes the stream from MuxSession.
        // It is idempotent: if the stream was already removed by an inbound FIN/RST, it is a no-op.
        // Use the ORIGINAL session (not currentSession()) to avoid closing an unrelated stream
        // on a reconnected session that restarted stream IDs from 1.
        await openedSession.closeStream(stream.id)
    }

    /// Bidirectional relay between `clientFD` and a `MuxStream`.
    ///
    /// Two concurrent tasks run inside a TaskGroup:
    ///   • client→mux: drains the client socket (via DispatchSource) and writes to the stream.
    ///   • mux→client: drains `stream.dataStream` and writes to the client socket.
    ///
    /// When either side ends (EOF, RST, or write error), the other is cancelled:
    ///   • teardownSource() cancels the DispatchSource, which finishes `clientStream`
    ///     via the cancel handler, causing the client→mux task to exit.
    ///   • group.cancelAll() cancels the mux→client task if it hasn't exited yet.
    private static func relayViaMux(
        clientFD: Int32,
        stream: MuxStream,
        logger: Logger
    ) async {
        let (clientStream, cont) = AsyncStream<Data>.makeStream()

        // Per-connection serial queue inheriting QoS from the shared pool.
        // Serial ordering guarantees the event handler finishes before the cancel handler runs,
        // so Darwin.read has completed before cont.finish() is called.
        let srcQueue = DispatchQueue(
            label: "io.kanata.proxy.relay.conn",
            target: relayTargetQueue
        )

        let src = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: srcQueue)
        src.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 65536)
            let bytesRead = Darwin.read(clientFD, &buf, 65536)
            if bytesRead > 0 {
                cont.yield(Data(buf[..<bytesRead]))
            } else if bytesRead == 0 || (bytesRead < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                cont.finish()
            }
        }
        src.setCancelHandler {
            cont.finish()
        }
        src.activate()

        func teardownSource() {
            cont.finish()
            src.cancel()
        }

        await withTaskGroup(of: Void.self) { group in
            // client → mux stream
            group.addTask {
                for await data in clientStream {
                    await stream.send(data)
                }
                // Don't send FIN here — handleConnection's closeStream handles it.
            }

            // mux stream → client
            group.addTask {
                for await data in stream.dataStream {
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
                            && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)
                        {
                            if errno != EINTR {
                                usleep(1000)  // 1ms backoff on EAGAIN/EWOULDBLOCK
                            }
                            continue
                        } else {
                            // Write error (e.g. client disconnected): stop relaying.
                            return
                        }
                    }
                }
                // dataStream ended: remote sent FIN/RST or tunnel died.
            }

            // First finished side triggers teardown of the other.
            _ = await group.next()
            teardownSource()
            group.cancelAll()
        }
    }
}

// MARK: - TunnelManager

/// Manages the single persistent `kanata-probe tcp-proxy` exec tunnel.
///
/// `runTunnelLoop()` runs indefinitely (call it once at startup inside a Task).
/// It establishes the exec session, wraps it in a `MuxSession`, and waits for it
/// to die before reconnecting. Exponential backoff is applied between attempts.
///
/// `currentSession()` returns the live `MuxSession`, or `nil` if the tunnel is
/// currently reconnecting.
@available(macOS 26.0, *)
actor TunnelManager {
    private let execRunner: any ExecRunner
    private let findApiserverPodUID: @Sendable () async -> String?
    private let logger: Logger
    private var session: MuxSession?

    init(
        execRunner: any ExecRunner,
        findApiserverPodUID: @escaping @Sendable () async -> String?,
        logger: Logger
    ) {
        self.execRunner = execRunner
        self.findApiserverPodUID = findApiserverPodUID
        self.logger = logger
    }

    /// Returns the current live `MuxSession`, or `nil` if the tunnel is down.
    /// Clears the cached session reference if the session has already died.
    func currentSession() async -> MuxSession? {
        guard let currentSession = session else { return nil }
        guard await currentSession.isAlive else {
            session = nil
            return nil
        }
        return currentSession
    }

    /// Continuously maintains the tunnel connection. Call exactly once at startup.
    func runTunnelLoop() async {
        var backoff: Double = 1.0
        let maxBackoff: Double = 30.0

        while !Task.isCancelled {
            // Find the apiserver pod UID.
            guard let podUID = await findApiserverPodUID() else {
                logger.debug("TunnelManager: apiserver pod not found — retrying in \(backoff)s")
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, maxBackoff)
                continue
            }

            // Start the persistent exec session running kanata-probe tcp-proxy.
            let execSession: any ExecSession
            do {
                guard
                    let execSessionResult = try await execRunner.startExec(
                        podUID: podUID,
                        params: ExecParams(
                            containerName: "kube-apiserver",
                            command: [
                                "/run/kanata/bin/kanata-probe",
                                "tcp-proxy",
                                "--upstream", "127.0.0.1:6443",
                            ],
                            tty: false,
                            stdin: true,
                            stdout: true,
                            stderr: false
                        )
                    )
                else {
                    logger.debug("TunnelManager: startExec returned nil — retrying in \(backoff)s")
                    try? await Task.sleep(for: .seconds(backoff))
                    backoff = min(backoff * 2, maxBackoff)
                    continue
                }
                execSession = execSessionResult
            } catch {
                logger.debug(
                    "TunnelManager: startExec failed — retrying in \(backoff)s",
                    metadata: ["error": "\(error)"]
                )
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, maxBackoff)
                continue
            }

            // Wrap in a MuxSession and publish it for handleConnection callers.
            let mux = MuxSession(session: execSession, logger: logger)
            session = mux
            backoff = 1.0
            logger.info("TunnelManager: tunnel established")

            // Block until the MuxSession reports it has terminated.
            await mux.waitUntilClosed()
            session = nil
            logger.warning("TunnelManager: tunnel closed — reconnecting in 1s")
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
