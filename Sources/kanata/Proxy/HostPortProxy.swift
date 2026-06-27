// HostPortProxy — listens on a host port for each extraPortMapping entry and
//                 performs an exec-based TCP relay to the endpoint pod via the Service's NodePort.
//
// Background:
//   Equivalent to kind's extraPortMappings feature (B2a).
//   Because direct TCP connectivity from the macOS host to a VM IP is not guaranteed,
//   an exec-based portforward tunnel is used, identical to APIServerProxy.
//   No DNS resolution (Service ClusterIP belt) is performed;
//   containerPort is interpreted as the NodePort number for Service lookup.
//
// Operation (per connection):
//   1. Find the Service whose nodePort matches containerPort.
//   2. Retrieve the Ready endpoint pod addresses from EndpointSlice for that Service.
//   3. Resolve the pod UID for the endpoint pod IP via findPodUID(byPodIP:).
//   4. Exec `kanata-probe portforward --host 127.0.0.1 --port <targetPort>` for that pod UID,
//      and bidirectionally relay using the same relayViaExec as APIServerProxy.
//
// No dependency on direct IP reachability:
//   Even if host → VM IP TCP results in EHOSTUNREACH, the exec tunnel works because
//   the process inside the VM connects to 127.0.0.1:targetPort,
//   requiring no host-side IP reachability to the VM.

import ClusterManager
import Darwin
import Foundation
import GatewayVM
import KanataCore
import Logging
import SwiftkubeModel

// MARK: - HostPortProxy

/// Exec-based host port proxy, one per extraPortMappings entry.
///
/// `start()` opens a listen socket for each mapping.
/// For each connection, it resolves the Service/endpoint and relays via exec portforward.
/// `stop()` cancels all sockets and in-flight relays.
public final class HostPortProxy: Sendable {

    // MARK: - Dependencies

    private let mappings: [ExtraPortMapping]
    private let serviceClient: any K8sServiceClient
    private let endpointSliceClient: any K8sEndpointSliceClient
    private let execRunner: any ExecRunner

    /// Converts an endpoint pod IP to a pod UID.
    /// Provided by implementing `findPodUIDByIP(_:) -> String?` on PodRuntimeImpl and injecting it here.
    /// (Wired up by the C1 owner; HostPortProxy receives it via a closure.)
    private let findPodUID: @Sendable (String) async -> String?

    /// Converts an endpoint pod IP to the first app container name used for exec.
    /// Resolved by PodRuntimeImpl.findPodContainerNameByIP. Returns nil if the container name is unknown.
    /// (Wired up by the C1 owner; replaces the hardcoded containerName="app" with a dynamic lookup.)
    private let findContainerName: @Sendable (String) async -> String?

    private let logger: Logger

    // MARK: - Cancellation

    private let cancelToken: CancelToken

    /// A Sendable reference-type cancellation flag.
    private final class CancelToken: @unchecked Sendable {
        var isCancelled: Bool = false
        let lock = NSLock()

        func cancel() { lock.withLock { isCancelled = true } }
        var value: Bool { lock.withLock { isCancelled } }
    }

    // MARK: - Relay target queue (same pattern as APIServerProxy)

    /// Process-shared target queue that runs all relay I/O on a dedicated high-QoS lane.
    private static let relayTargetQueue = DispatchQueue(
        label: "io.kanata.hostport.relay.pool",
        qos: .userInitiated,
        attributes: .concurrent
    )

    // MARK: - init

    /// - Parameters:
    ///   - mappings: NodeDescriptor.extraPortMappings. Only TCP entries are processed; others are skipped.
    ///   - serviceClient: K8s API client for listing Services.
    ///   - endpointSliceClient: K8s API client for listing EndpointSlices.
    ///   - execRunner: ExecRunner that opens exec tunnels into pods.
    ///   - findPodUID: Closure to convert a pod IP to a pod UID. Injected from PodRuntimeImpl.findPodUIDByIP.
    ///   - findContainerName: Closure to convert a pod IP to the first app container name.
    ///                        Injected from PodRuntimeImpl.findPodContainerNameByIP.
    ///                        If nil is returned, exec is skipped and the connection is closed.
    ///   - logger: Logger.
    public init(
        mappings: [ExtraPortMapping],
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        execRunner: any ExecRunner,
        findPodUID: @escaping @Sendable (String) async -> String?,
        findContainerName: @escaping @Sendable (String) async -> String?,
        logger: Logger
    ) {
        self.mappings = mappings
        self.serviceClient = serviceClient
        self.endpointSliceClient = endpointSliceClient
        self.execRunner = execRunner
        self.findPodUID = findPodUID
        self.findContainerName = findContainerName
        self.logger = logger
        self.cancelToken = CancelToken()
    }

    // MARK: - Public API

    /// Async loop that starts a listener for each mapping.
    /// Exits on Task cancellation or a call to `stop()`.
    public func start() async {
        // Skip non-TCP protocols (UDP/SCTP are not supported via exec-based tunnel)
        let tcpMappings = mappings.filter {
            $0.`protocol`.uppercased() == "TCP"
        }
        guard !tcpMappings.isEmpty else {
            logger.info("HostPortProxy: no TCP extraPortMappings — skipping startup")
            return
        }

        await withTaskGroup(of: Void.self) { group in
            for mapping in tcpMappings {
                let capturedMapping = mapping
                group.addTask { [self] in
                    await self.runListener(mapping: capturedMapping)
                }
            }
            await group.waitForAll()
        }
    }

    /// Stops all listeners and in-flight relays (graceful).
    public func stop() {
        cancelToken.cancel()
        logger.info("HostPortProxy: stop() called — cancelling all listeners")
    }

    // MARK: - Per-mapping listener

    /// Listen + accept loop for one mapping.
    /// Manages spawned connection tasks in a withTaskGroup and calls cancelAll()
    /// to tear down all relays when stop() is called or Task cancellation is detected.
    private func runListener(mapping: ExtraPortMapping) async {
        let listenAddr = mapping.listenAddress.isEmpty ? "127.0.0.1" : mapping.listenAddress
        let hostPort = Int32(mapping.hostPort)
        let nodePort = mapping.containerPort  // containerPort is interpreted as the NodePort number

        guard let serverFD = makeListenSocket(address: listenAddr, port: hostPort) else {
            return
        }
        defer { Darwin.close(serverFD) }

        logger.info(
            "HostPortProxy: listening",
            metadata: [
                "address": .string("\(listenAddr):\(hostPort)"),
                "nodePort": .string("\(nodePort)"),
            ]
        )

        // Manage the accept loop and each connection task together in a withTaskGroup.
        // When the accept loop detects stop() → cancelToken.value == true,
        // it calls group.cancelAll() to cooperatively cancel all relay tasks in the group.
        await withTaskGroup(of: Void.self) { group in
            while !Task.isCancelled && !cancelToken.value {
                let clientFD = Darwin.accept(serverFD, nil, nil)
                if clientFD < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        try? await Task.sleep(for: .milliseconds(20))
                        // Re-check cancellation state after sleeping
                        if Task.isCancelled || cancelToken.value {
                            break
                        }
                        continue
                    }
                    if errno == EINTR { continue }
                    logger.debug(
                        "HostPortProxy: accept failed",
                        metadata: [
                            "address": .string("\(listenAddr):\(hostPort)"),
                            "errno": .string("\(errno)"),
                        ]
                    )
                    try? await Task.sleep(for: .milliseconds(100))
                    if Task.isCancelled || cancelToken.value {
                        break
                    }
                    continue
                }

                let execRunner = self.execRunner
                let serviceClient = self.serviceClient
                let endpointSliceClient = self.endpointSliceClient
                let findPodUID = self.findPodUID
                let findContainerName = self.findContainerName
                let connLogger = self.logger
                let cancelToken = self.cancelToken
                // Use group.addTask instead of Task.detached to keep tasks under group management.
                // After the accept loop breaks, group.waitForAll() waits for all relays to finish;
                // on cancellation, cancelAll() tears them down.
                group.addTask {
                    // Early check for Task cancellation or cancelToken
                    guard !Task.isCancelled && !cancelToken.value else {
                        Darwin.close(clientFD)
                        return
                    }
                    await Self.handleConnection(
                        clientFD: clientFD,
                        nodePort: nodePort,
                        serviceClient: serviceClient,
                        endpointSliceClient: endpointSliceClient,
                        execRunner: execRunner,
                        findPodUID: findPodUID,
                        findContainerName: findContainerName,
                        logger: connLogger
                    )
                }
            }

            // The accept loop has exited (via stop() or Task cancellation),
            // so cancel and tear down all in-flight connection tasks.
            group.cancelAll()
        }
    }

    // MARK: - Socket creation

    /// Creates a socket that listens on `address:port` and returns the file descriptor.
    /// Returns nil on failure (non-fatal).
    private func makeListenSocket(address: String, port: Int32) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logger.warning(
                "HostPortProxy: socket() failed",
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
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(address)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 {
            logger.warning(
                "HostPortProxy: bind \(address):\(port) failed — continuing without proxy",
                metadata: ["errno": .string("\(errno)")]
            )
            Darwin.close(fd)
            return nil
        }

        if Darwin.listen(fd, SOMAXCONN) != 0 {
            logger.warning(
                "HostPortProxy: listen() failed",
                metadata: ["errno": .string("\(errno)")]
            )
            Darwin.close(fd)
            return nil
        }

        return fd
    }

    // MARK: - Per-connection handler

    /// Performs Service/endpoint resolution → exec portforward → bidirectional relay for clientFD.
    /// On Task cancellation, returns early; fd closing is delegated to the
    /// DispatchSource cancel handler inside relayViaExec (or to defer if relayViaExec was not reached).
    private static func handleConnection(
        clientFD: Int32,
        nodePort: Int,
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        execRunner: any ExecRunner,
        findPodUID: @Sendable (String) async -> String?,
        findContainerName: @Sendable (String) async -> String?,
        logger: Logger
    ) async {
        // If cancelled before reaching relayViaExec, close the fd here and return.
        // If relayViaExec is entered, the DispatchSource cancel handler takes responsibility for closing.
        var reachedRelay = false
        defer {
            if !reachedRelay {
                Darwin.close(clientFD)
            }
        }

        // Early Task cancellation check
        guard !Task.isCancelled else { return }

        let flags = Darwin.fcntl(clientFD, F_GETFL)
        _ = Darwin.fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

        // Service / endpoint resolution
        guard
            let (podUID, podIP, targetPort) = await resolveEndpoint(
                nodePort: nodePort,
                serviceClient: serviceClient,
                endpointSliceClient: endpointSliceClient,
                findPodUID: findPodUID,
                logger: logger
            )
        else {
            logger.warning(
                "HostPortProxy: endpoint resolution failed — closing connection",
                metadata: ["nodePort": .string("\(nodePort)")]
            )
            return
        }

        // Dynamically resolve the container name from the pod IP.
        // Since kanata-probe portforward forwards to the VM-internal loopback of any container,
        // the first app container name is used (pods typically have a single container).
        guard let containerName = await findContainerName(podIP) else {
            logger.warning(
                "HostPortProxy: could not resolve container name — closing connection",
                metadata: ["podUID": .string(podUID), "nodePort": .string("\(nodePort)")]
            )
            return
        }

        // Establish exec portforward tunnel + relay.
        // `kanata-probe portforward` connects to 127.0.0.1:targetPort
        // (uses VM-internal loopback, so no direct IP reachability from host to VM is needed).
        let session: any ExecSession
        do {
            guard
                let execSession = try await execRunner.startExec(
                    podUID: podUID,
                    params: ExecParams(
                        containerName: containerName,
                        command: [
                            "/run/kanata/bin/kanata-probe",
                            "portforward",
                            "--host", "127.0.0.1",
                            "--port", "\(targetPort)",
                        ],
                        tty: false,
                        stdin: true,
                        stdout: true,
                        stderr: false
                    )
                )
            else {
                logger.warning(
                    "HostPortProxy: startExec returned nil",
                    metadata: ["podUID": .string(podUID), "nodePort": .string("\(nodePort)")]
                )
                return
            }
            session = execSession
        } catch {
            logger.warning(
                "HostPortProxy: startExec failed",
                metadata: [
                    "podUID": .string(podUID),
                    "nodePort": .string("\(nodePort)"),
                    "error": .string("\(error)"),
                ]
            )
            return
        }

        // Re-check cancellation state before entering the relay
        guard !Task.isCancelled else { return }

        // Delegate fd closing to relayViaExec (performed inside the DispatchSource cancel handler).
        // From this point on, the defer { Darwin.close(clientFD) } is disabled.
        reachedRelay = true
        let connected = await relayViaExec(clientFD: clientFD, session: session)
        if !connected {
            logger.debug(
                "HostPortProxy: no response from upstream via portforward tunnel",
                metadata: ["podUID": .string(podUID), "nodePort": .string("\(nodePort)")]
            )
        }
    }

    // MARK: - Service / endpoint resolution

    /// Finds the Service matching nodePort and returns the pod UID, pod IP, and targetPort for a Ready endpoint.
    ///
    /// - The API call is a list (on-demand). Per-connection latency is incurred, but this is preferred
    ///   to avoid coupling to a resident informer; simplicity takes priority.
    /// - Returns nil if no Service with the given nodePort is found, or if there are no endpoints.
    private static func resolveEndpoint(
        nodePort: Int,
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        findPodUID: @Sendable (String) async -> String?,
        logger: Logger
    ) async -> (podUID: String, podIP: String, targetPort: Int32)? {

        // Fetch the Service list
        let services: [core.v1.Service]
        do {
            (services, _) = try await serviceClient.listServices()
        } catch {
            logger.warning(
                "HostPortProxy: failed to list Services",
                metadata: ["error": .string("\(error)")]
            )
            return nil
        }

        // Find the Service whose nodePort matches.
        // Compared against Service.spec.ports[].nodePort.
        guard
            let (targetSvc, targetSvcPort) = findServiceByNodePort(
                services: services,
                nodePort: nodePort
            )
        else {
            logger.debug(
                "HostPortProxy: no Service matching nodePort",
                metadata: ["nodePort": .string("\(nodePort)")]
            )
            return nil
        }

        guard
            let ns = targetSvc.metadata?.namespace,
            let name = targetSvc.metadata?.name
        else { return nil }

        // Fetch the EndpointSlice list
        let slices: [RawEndpointSlice]
        do {
            (slices, _) = try await endpointSliceClient.listEndpointSlices()
        } catch {
            logger.warning(
                "HostPortProxy: failed to list EndpointSlices",
                metadata: ["error": .string("\(error)")]
            )
            return nil
        }

        // Filter EndpointSlices that correspond to the target Service
        let svcKey = "\(ns)/\(name)"
        let svcSlices = slices.filter { slice in
            guard
                let sliceNS = slice.metadata.namespace,
                let svcName = slice.metadata.labels?["kubernetes.io/service-name"]
            else { return false }
            return "\(sliceNS)/\(svcName)" == svcKey
        }

        // Resolve the concrete container targetPort.
        //   - A numeric targetPort resolves directly.
        //   - A NAMED targetPort (e.g. "http") is resolved against the Service's EndpointSlice
        //     ports[] (matched by Service port name), mirroring ProxyReconciler. This is the only
        //     correct source when the container port differs from the Service-facing port.
        let proto = (targetSvcPort.protocol ?? "TCP").lowercased()
        let targetPort: Int32
        if let resolved = EndpointPortResolver.resolve(
            svcPortName: targetSvcPort.name,
            svcTargetPort: targetSvcPort.targetPort,
            slices: svcSlices,
            proto: proto
        ) {
            targetPort = resolved
        } else {
            // Genuine fallback: a named targetPort that no EndpointSlice port resolves
            // (e.g. EndpointSlice not yet propagated). Fall back to the Service-facing port.
            targetPort = targetSvcPort.port
            logger.debug(
                "HostPortProxy: named targetPort unresolved — falling back to svcPort",
                metadata: [
                    "service": .string(svcKey),
                    "svcPort": .string("\(targetSvcPort.port)"),
                ]
            )
        }

        // Collect Ready IPv4 endpoint addresses
        let readyAddresses: [String] = svcSlices.flatMap { slice -> [String] in
            guard slice.addressType == "IPv4" else { return [] }
            return slice.endpoints.flatMap { ep -> [String] in
                // A nil conditions.ready is treated as true (per K8s spec)
                guard ep.conditions?.ready != false else { return [] }
                return ep.addresses
            }
        }

        guard !readyAddresses.isEmpty else {
            logger.debug(
                "HostPortProxy: no Ready endpoints found",
                metadata: ["service": .string(svcKey), "nodePort": .string("\(nodePort)")]
            )
            return nil
        }

        // Use the first Ready endpoint for which a pod UID can be resolved
        for podIP in readyAddresses {
            if let uid = await findPodUID(podIP) {
                logger.debug(
                    "HostPortProxy: endpoint resolved",
                    metadata: [
                        "service": .string(svcKey),
                        "podIP": .string(podIP),
                        "podUID": .string(uid),
                        "targetPort": .string("\(targetPort)"),
                    ]
                )
                return (podUID: uid, podIP: podIP, targetPort: targetPort)
            }
        }

        logger.debug(
            "HostPortProxy: Ready endpoints exist but pod UID could not be resolved",
            metadata: [
                "service": .string(svcKey),
                "addresses": .string(readyAddresses.joined(separator: ",")),
            ]
        )
        return nil
    }

    /// Finds the Service in the list that matches nodePort and returns (Service, matched ServicePort).
    ///
    /// targetPort resolution is intentionally NOT performed here: a named targetPort can only be
    /// resolved against the Service's EndpointSlice ports[], which the caller fetches. Returning the
    /// raw ServicePort lets the caller resolve numeric vs. named uniformly via EndpointPortResolver.
    private static func findServiceByNodePort(
        services: [core.v1.Service],
        nodePort: Int
    ) -> (core.v1.Service, core.v1.ServicePort)? {
        for svc in services {
            guard
                let spec = svc.spec,
                let ports = spec.ports
            else { continue }
            for svcPort in ports {
                guard
                    let np = svcPort.nodePort,
                    Int(np) == nodePort
                else { continue }

                return (svc, svcPort)
            }
        }
        return nil
    }

    // MARK: - relayViaExec (same pattern as APIServerProxy)

    /// Bidirectional relay between clientFD and an exec session.
    /// Returns true if at least 1 byte was received on exec stdout (proving upstream connectivity).
    ///
    /// Responsibility for closing fd:
    ///   This function is always responsible for closing clientFD.
    ///   The defer { Darwin.close(clientFD) } in handleConnection is disabled by setting
    ///   reachedRelay = true before calling relayViaExec, so this function performs the only close.
    ///
    ///   Ordering of DispatchSource cancellation and fd close:
    ///     Because relayTargetQueue is a concurrent queue, the execution order of the event handler
    ///     and cancel handler is not guaranteed. To address this, a dedicated serial queue is created
    ///     for each source and used as that source's target queue.
    ///     On a serial queue, event handler and cancel handler execute sequentially,
    ///     guaranteeing that the event handler (Darwin.read) has completed by the time
    ///     the cancel handler runs.
    ///     The cancel handler calls cont.finish() → Darwin.close(clientFD) in that order,
    ///     preventing reads against an already-closed fd.
    private static func relayViaExec(
        clientFD: Int32,
        session: any ExecSession
    ) async -> Bool {
        let (clientStream, cont) = AsyncStream<Data>.makeStream()

        // Create a dedicated serial queue per connection.
        // This guarantees that the event handler and cancel handler execute sequentially on the same serial queue,
        // ensuring that Darwin.read in the event handler has completed before the cancel handler runs.
        // Specifying relayTargetQueue as the targetQueue inherits QoS from the shared pool.
        let srcQueue = DispatchQueue(
            label: "io.kanata.hostport.relay.conn",
            target: relayTargetQueue
        )

        // clientFD → AsyncStream bridge (DispatchSource-based, non-blocking)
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
        // cancel handler: guaranteed to run after the event handler on srcQueue (serial).
        // Therefore, cont.finish() → Darwin.close(clientFD) order ensures no reads against a closed fd.
        src.setCancelHandler {
            cont.finish()
            Darwin.close(clientFD)
        }
        src.activate()

        // Synchronous cleanup to ensure DispatchSource is closed on every exit path
        // (normal exit, half-closed EOF, Task cancellation, exec failure).
        //   src.cancel() → cancel handler runs cont.finish() → Darwin.close(clientFD).
        //   cont.finish() also terminates clientStream on the stdin task side (idempotent).
        func teardownSource() {
            cont.finish()
            src.cancel()
        }

        // Async cleanup to ensure the exec session is closed on every exit path.
        // session.cancel() is async and cannot be called from a synchronous defer.
        // If this Task itself has been cancelled by stop(), `await session.cancel()` inside a
        // cancelled Task may be interrupted, so it is run on a Task.detached to guarantee completion.
        func teardownSession() async {
            let capturedSession = session
            await Task.detached { await capturedSession.cancel() }.value
        }

        // withTaskGroup(of: Bool.self):
        //   - The exec stdout task returns "received from upstream" (Bool).
        //   - Collect the result of whichever task finishes first, cancel the other, and exit.
        // withTaskGroup waits for all child tasks to complete before returning (structured concurrency).
        // Therefore, after this block exits — whether via normal completion or Task cancellation
        // from stop() → cancelAll() — the bidirectional relay loop is guaranteed to have finished.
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
                                && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)
                            {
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

            // When either side finishes, cancel the other and close the relay.
            // group.next() may return nil on Task cancellation (child exits early due to cancel).
            let result = (await group.next()) ?? false
            group.cancelAll()
            return result
        }

        // Normal exit, half-closed EOF, cancellation, or exec failure — all paths pass through here.
        // (withTaskGroup waits for children to complete before returning, so this is always reached even on Task cancellation.)
        teardownSource()
        await teardownSession()

        return gotData
    }
}
