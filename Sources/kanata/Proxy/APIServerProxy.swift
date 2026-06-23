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

    // MARK: - Concurrency gate (D2 fix)

    /// Maximum number of simultaneous handleConnection tasks.
    /// Prevents unbounded Task.detached spawning from exhausting fds on burst traffic.
    /// Using 64 rather than 32: kubectl can issue short bursts of concurrent requests
    /// (e.g. informer reconnects), and dropping connections causes RST which breaks clients.
    private static let maxConcurrentConnections = 64

    /// Semaphore-backed gate: suspends the accept loop until a slot frees rather than dropping.
    /// Dropping (RST) is worse than backpressure for kubectl clients, which do not retry RSTs.
    ///
    /// `release()` is synchronous — callers can invoke it directly from a `defer` block without
    /// wrapping in a fire-and-forget Task, so the slot is freed on every exit path including
    /// Task cancellation. `acquire()` is async (DispatchSemaphore.wait() offloaded to a
    /// global queue) so the accept loop suspends cleanly without blocking a thread.
    private final class ConnectionGate: @unchecked Sendable {
        private let semaphore: DispatchSemaphore

        init(limit: Int) {
            self.semaphore = DispatchSemaphore(value: limit)
        }

        /// Suspends until a slot is available, then acquires it.
        /// Offloads the blocking semaphore wait to a global queue so the Swift concurrency
        /// thread pool is not stalled.
        /// Caller MUST call release() exactly once when the connection is done.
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

            // D2 fix: acquire a concurrency slot before spawning.
            // acquire() suspends (backpressure) until a slot is free rather than dropping the
            // connection, so kubectl clients never receive an RST at moderate concurrency.
            // The matching release() is called inside handleConnection's defer — guaranteed on
            // every exit path including retries-exhausted, throws, and Task cancellation.
            await connectionGate.acquire()

            let execRunner = self.execRunner
            let findApiserverPodUID = self.findApiserverPodUID
            let retryCount = self.retryCount
            let retryDelaySeconds = self.retryDelaySeconds
            let relayLogger = self.logger
            let gate = self.connectionGate
            Task.detached {
                await Self.handleConnection(
                    clientFD: clientFD,
                    execRunner: execRunner,
                    findApiserverPodUID: findApiserverPodUID,
                    retryCount: retryCount,
                    retryDelaySeconds: retryDelaySeconds,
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

    /// Establishes a bidirectional relay between clientFD and exec (kanata-probe portforward).
    /// Retries up to retryCount times if portforward exits immediately with code 1 (ECONNREFUSED).
    ///
    /// `gate` must have been acquired by the caller (run()). This function releases it via defer
    /// on all exit paths — success, retries-exhausted, startExec throw, and Task cancellation.
    /// This guarantees the slot is freed promptly (not after a fire-and-forget Task completes).
    private static func handleConnection(
        clientFD: Int32,
        execRunner: any ExecRunner,
        findApiserverPodUID: @Sendable () async -> String?,
        retryCount: Int,
        retryDelaySeconds: Double,
        gate: ConnectionGate,
        logger: Logger
    ) async {
        // Release the concurrency gate slot on every exit path.
        // Defers execute LIFO: Darwin.close(clientFD) runs first, then gate.release() runs.
        // gate.release() is synchronous (DispatchSemaphore.signal) so it can be called directly
        // from a defer block — no fire-and-forget Task needed, and no risk of the slot leaking
        // under Task cancellation.
        defer { gate.release() }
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
    ///
    /// D1 fix — resource teardown on ALL exit paths:
    ///   teardownSource(): src.cancel() → cancel handler runs cont.finish() → no dangling DispatchSource.
    ///   teardownSession(): runs session.cancel() on a Task.detached to guarantee completion even when
    ///     this Task is itself cancelled, ensuring the underlying gRPC connection is closed.
    ///
    ///   Ordering of DispatchSource cancellation and fd close:
    ///     A dedicated serial queue (srcQueue) is created per connection.
    ///     Because the event handler and cancel handler execute sequentially on the same serial queue,
    ///     Darwin.read in the event handler is guaranteed to have completed before the cancel handler runs.
    ///     The cancel handler calls cont.finish() first, terminating clientStream cleanly.
    ///     clientFD is closed by handleConnection's defer { Darwin.close(clientFD) } (unchanged).
    private static func relayViaExec(
        clientFD: Int32,
        session: any ExecSession
    ) async -> Bool {
        let (clientStream, cont) = AsyncStream<Data>.makeStream()

        // Create a dedicated serial queue per connection.
        // This guarantees that the event handler and cancel handler execute sequentially,
        // so Darwin.read has completed before the cancel handler runs.
        // Specifying relayTargetQueue as the targetQueue inherits QoS from the shared pool.
        let srcQueue = DispatchQueue(
            label: "io.kanata.proxy.relay.conn",
            target: relayTargetQueue
        )

        // clientFD → AsyncStream bridge (DispatchSource-based, non-blocking)
        let src = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: srcQueue)
        src.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(clientFD, &buf, 65536)
            if n > 0 {
                cont.yield(Data(buf[..<n]))
            } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                cont.finish()
            }
        }
        // cancel handler: runs after event handler on srcQueue (serial).
        // Finishes clientStream so the stdin task exits cleanly.
        src.setCancelHandler {
            cont.finish()
        }
        src.activate()

        // Synchronous cleanup to ensure DispatchSource is cancelled on every exit path.
        // cont.finish() is idempotent; src.cancel() triggers the cancel handler on srcQueue.
        func teardownSource() {
            cont.finish()
            src.cancel()
        }

        // Async cleanup to ensure the exec session is closed on every exit path.
        // session.cancel() is async and cannot be called from a synchronous defer.
        // Run on Task.detached so cancellation of the current Task does not skip teardown
        // (gRPC channel close must complete to release the underlying unix socket fd).
        func teardownSession() async {
            let s = session
            await Task.detached { await s.cancel() }.value
        }

        // withTaskGroup(of: Bool.self): the exec stdout task returns `received`.
        // Collect the result of whichever task finishes first, then immediately tear down BOTH
        // the DispatchSource and the exec session BEFORE waiting for the remaining child.
        //
        // Ordering is critical (FIX 1 — deadlock prevention):
        //   teardownSource() → cont.finish() + src.cancel() → clientStream ends → stdin task exits.
        //   teardownSession() → session.cancel() → serverEvents finishes → stdout task exits.
        // Calling these INSIDE the group closure (before withTaskGroup returns) breaks the
        // potential deadlock where the group waits for a child that is blocked on serverEvents,
        // and serverEvents only terminates after session.cancel() — which was previously called
        // AFTER the group returned, causing handleConnection to never exit for long-lived watches.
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

            // When either side finishes, tear down source and session BEFORE cancelling/waiting
            // for the remaining child. This guarantees the lingering child's async-for loop
            // terminates (clientStream via cont.finish(), serverEvents via session.cancel()),
            // so withTaskGroup can collect both children and return promptly.
            // group.next() may return nil on Task cancellation (child exits early due to cancel).
            let result = (await group.next()) ?? false
            teardownSource()
            await teardownSession()
            group.cancelAll()
            return result
        }

        return gotData
    }
}
