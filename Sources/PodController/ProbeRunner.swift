// ProbeRunner.swift — liveness / readiness / startup probe implementation
//
// K8s probe types:
//   - exec:      Execute a command inside the container; exit code 0 = success
//   - httpGet:   HTTP GET to host:port from within the Pod's netns; 200-399 = success
//   - tcpSocket: TCP connect to host:port from within the Pod's netns; connection established = success
//
// M14: in-VM-netns probe
//   Pods run inside an isolated VM on vmnet, so the macOS host cannot reach podIP directly
//   (ADR-0005: asymmetric routing prevents replies from returning). Therefore httpGet / tcpSocket
//   are executed as shell commands inside the target container (= shares the VM root netns)
//   rather than via host-side URLSession / NWConnection. This unifies them with the exec probe path.
//   https in httpGet skips TLS verification (--insecure), matching kubelet behavior.
//
// M15: Eliminating dependency on in-container tools
//   httpGet / tcpSocket invoke the kanata-probe binary injected via virtiofs using direct execve.
//   All dependency on sh / curl / wget / nc is eliminated, enabling distroless / scratch-based images.
//
// Probe types:
//   - startup:   Suppresses liveness/readiness until it succeeds
//   - liveness:  Triggers a container restart on failure (via ContainerRestarter)
//   - readiness: Sets the Pod's Ready condition to False on failure
//
// Probe configuration fields:
//   initialDelaySeconds (default 0)
//   periodSeconds       (default 10)
//   timeoutSeconds      (default 1)
//   successThreshold    (default 1)
//   failureThreshold    (default 3)

import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeModel

// MARK: - ProbeType

enum ProbeType: Sendable {
    case startup
    case liveness
    case readiness
}

// MARK: - ProbeSpec

/// Defines how a probe is executed. Converted from a SwiftkubeModel Probe.
enum ProbeSpec: Sendable {
    case exec(command: [String])
    case httpGet(host: String, port: Int, path: String, scheme: String, headers: [(String, String)])
    case tcpSocket(host: String, port: Int)

    /// Converts from a SwiftkubeModel `core.v1.Probe`. podIP is the default host for httpGet/tcpSocket.
    /// containerPorts is the container's declared ports, used to resolve named ports and to
    /// derive the fallback port (first declared port, else 80). `logger`, when provided, warns
    /// on an unresolvable named port before falling back.
    static func from(
        _ probe: core.v1.Probe, podIP: String,
        containerPorts: [core.v1.ContainerPort]?, logger: Logger? = nil
    ) -> ProbeSpec? {
        if let exec = probe.exec {
            let cmd = exec.command ?? []
            guard !cmd.isEmpty else { return nil }
            return .exec(command: cmd)
        }
        if let http = probe.httpGet {
            let host = (http.host.flatMap { $0.isEmpty ? nil : $0 }) ?? podIP
            let port = resolvePort(http.port, containerPorts: containerPorts, kind: "httpGet", logger: logger)
            let path = http.path ?? "/"
            let scheme = (http.scheme ?? "HTTP").lowercased()
            let hdrs = (http.httpHeaders ?? []).map { ($0.name, $0.value) }
            return .httpGet(host: host, port: port, path: path, scheme: scheme, headers: hdrs)
        }
        if let tcp = probe.tcpSocket {
            let host = (tcp.host.flatMap { $0.isEmpty ? nil : $0 }) ?? podIP
            let port = resolvePort(tcp.port, containerPorts: containerPorts, kind: "tcpSocket", logger: logger)
            return .tcpSocket(host: host, port: port)
        }
        return nil
    }

    /// Resolves a probe port via NamedPortResolver, falling back to the first declared
    /// containerPort (else 80) when a named port cannot be matched. Warns on an unresolved name.
    private static func resolvePort(
        _ port: IntOrString, containerPorts: [core.v1.ContainerPort]?,
        kind: String, logger: Logger?
    ) -> Int {
        if let resolved = NamedPortResolver.resolve(port, containerPorts: containerPorts) {
            return resolved
        }
        let fallback = containerPorts?.first.map { Int($0.containerPort) } ?? 80
        logger?.warning(
            "probe: unresolved named port, falling back",
            metadata: ["kind": .string(kind), "fallbackPort": .stringConvertible(fallback)])
        return fallback
    }
}

// MARK: - ProbeConfig

/// Threshold configuration for a probe.
struct ProbeConfig: Sendable {
    let initialDelaySeconds: Int
    let periodSeconds: Int
    let timeoutSeconds: Int
    let successThreshold: Int
    let failureThreshold: Int

    static func from(_ probe: core.v1.Probe) -> ProbeConfig {
        ProbeConfig(
            initialDelaySeconds: Int(probe.initialDelaySeconds ?? 0),
            periodSeconds: max(1, Int(probe.periodSeconds ?? 10)),
            timeoutSeconds: max(1, Int(probe.timeoutSeconds ?? 1)),
            successThreshold: max(1, Int(probe.successThreshold ?? 1)),
            failureThreshold: max(1, Int(probe.failureThreshold ?? 3))
        )
    }
}

// MARK: - ProbeState

/// State of a single probe. Not thread-safe — only modified within the ProbeRunner actor.
struct ProbeState {
    var successCount: Int = 0
    var failureCount: Int = 0
    /// Most recent success/failure. nil means not yet executed.
    var lastSuccess: Bool?
}

// MARK: - ProbeRunner

/// Actor that manages all probes for a single container.
/// Created by PodController after Pod startup and cancelled on Pod stop.
actor ProbeRunner {
    /// Triage toggle: when KANATA_DISABLE_PROBES=1, skip all probes and always treat them as success.
    /// No startExec calls are made, completely eliminating loopback gRPC load.
    /// When unset (default), probes run as normal.
    private static let probesDisabled =
        ProcessInfo.processInfo.environment["KANATA_DISABLE_PROBES"] == "1"

    private let podUID: String
    private let containerName: String
    private let podIP: String
    private let execRunner: any ExecRunner
    private let restarter: (any ContainerRestarter)?
    private let readinessCallback: @Sendable (Bool) async -> Void
    /// Callback for emitting probe-related K8s events (Unhealthy / Killing).
    /// Parameters: (probeType: String, reason: String, message: String).
    private let eventCallback: @Sendable (String, String, String) async -> Void
    private let logger: Logger

    /// Whether the startup probe has passed. Liveness/readiness are suppressed until it does.
    private var startupPassed: Bool

    /// Whether a readiness probe is configured. Used to synthesize readiness=true on startup success
    /// when no readiness probe exists (otherwise the container would never become Ready).
    private var hasReadinessProbe: Bool = false

    /// Handles of currently running Tasks. Stopped via cancel().
    private var tasks: [Task<Void, Never>] = []

    init(
        podUID: String,
        containerName: String,
        podIP: String,
        execRunner: any ExecRunner,
        restarter: (any ContainerRestarter)?,
        readinessCallback: @escaping @Sendable (Bool) async -> Void,
        eventCallback: @escaping @Sendable (String, String, String) async -> Void = { _, _, _ in },
        logger: Logger
    ) {
        self.podUID = podUID
        self.containerName = containerName
        self.podIP = podIP
        self.execRunner = execRunner
        self.restarter = restarter
        self.readinessCallback = readinessCallback
        self.eventCallback = eventCallback
        self.logger = logger
        self.startupPassed = true  // If there is no startup probe, treat as already passed
    }

    /// Starts the probes. startup / liveness / readiness can all be added at once.
    func start(
        startup: (spec: ProbeSpec, config: ProbeConfig)? = nil,
        liveness: (spec: ProbeSpec, config: ProbeConfig)? = nil,
        readiness: (spec: ProbeSpec, config: ProbeConfig)? = nil
    ) {
        self.hasReadinessProbe = (readiness != nil)

        if startup != nil {
            startupPassed = false
        }

        if let startupProbe = startup {
            let startupTask: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.runLoop(type: .startup, spec: startupProbe.spec, config: startupProbe.config)
            }
            tasks.append(startupTask)
        }
        if let livenessProbe = liveness {
            let livenessTask: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.runLoop(type: .liveness, spec: livenessProbe.spec, config: livenessProbe.config)
            }
            tasks.append(livenessTask)
        }
        if let readinessProbe = readiness {
            let readinessTask: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.runLoop(type: .readiness, spec: readinessProbe.spec, config: readinessProbe.config)
            }
            tasks.append(readinessTask)
        }
    }

    /// Stops all probes.
    func stop() {
        for task in tasks { task.cancel() }
        tasks.removeAll()
    }

    // MARK: - Probe loop

    private func runLoop(type: ProbeType, spec: ProbeSpec, config: ProbeConfig) async {
        // initialDelaySeconds
        if config.initialDelaySeconds > 0 {
            try? await Task.sleep(for: .seconds(config.initialDelaySeconds))
        }

        var state = ProbeState()

        while !Task.isCancelled {
            // Wait until startup passes before running liveness/readiness
            if type != .startup {
                while !startupPassed && !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                }
                if Task.isCancelled { return }
            }

            let success = await executeProbe(spec: spec, timeoutSeconds: config.timeoutSeconds)

            if success {
                state.failureCount = 0
                state.successCount += 1
                state.lastSuccess = true

                logger.debug(
                    "probe success",
                    metadata: [
                        "pod": .string(podUID), "container": .string(containerName),
                        "type": .string("\(type)"), "successCount": .stringConvertible(state.successCount),
                    ])

                if state.successCount >= config.successThreshold {
                    await handleSuccess(type: type, state: &state, config: config)
                    // Startup probe only needs to succeed once; exit the loop so it stops running.
                    if type == .startup { return }
                }
            } else {
                state.successCount = 0
                state.failureCount += 1
                state.lastSuccess = false

                logger.debug(
                    "probe failure",
                    metadata: [
                        "pod": .string(podUID), "container": .string(containerName),
                        "type": .string("\(type)"), "failureCount": .stringConvertible(state.failureCount),
                    ])

                if state.failureCount >= config.failureThreshold {
                    await handleFailure(type: type, state: &state, config: config)
                    // Container is restarted after liveness/startup failure, so exit this loop
                    if type == .liveness || type == .startup { return }
                    // After readiness failure, reset count and continue
                    state.failureCount = 0
                }
            }

            // Wait for periodSeconds
            try? await Task.sleep(for: .seconds(config.periodSeconds))
        }
    }

    private func handleSuccess(type: ProbeType, state: inout ProbeState, config: ProbeConfig) async {
        switch type {
        case .startup:
            logger.info(
                "probe: startup passed",
                metadata: ["pod": .string(podUID), "container": .string(containerName)])
            startupPassed = true
            // If no readiness probe is configured, synthesize readiness=true now so the container
            // becomes Ready after startup succeeds (otherwise it would stay NotReady forever).
            if !hasReadinessProbe { await readinessCallback(true) }
            // Reset count after startup succeeds (no need to re-check)
            state.successCount = 0

        case .readiness:
            logger.info(
                "probe: readiness ready",
                metadata: ["pod": .string(podUID), "container": .string(containerName)])
            await readinessCallback(true)
            state.successCount = 0

        case .liveness:
            // liveness success is only recorded
            state.successCount = 0
        }
    }

    private func handleFailure(type: ProbeType, state: inout ProbeState, config: ProbeConfig) async {
        switch type {
        case .startup:
            logger.warning(
                "probe: startup failed (failureThreshold reached), triggering restart",
                metadata: [
                    "pod": .string(podUID), "container": .string(containerName),
                    "failureThreshold": .stringConvertible(config.failureThreshold),
                ])
            // M4: Emit Unhealthy event for startup probe failure
            await eventCallback(
                "Startup", "Unhealthy",
                "Startup probe failed for container \(containerName) after \(config.failureThreshold) consecutive failures")
            // Emit Killing event before triggering restart
            await eventCallback(
                "Startup", "Killing",
                "Container \(containerName) failed startup probe, will be restarted")
            await restarter?.restartContainer(podUID: podUID, containerName: containerName)

        case .liveness:
            logger.warning(
                "probe: liveness failed (failureThreshold reached), triggering restart",
                metadata: [
                    "pod": .string(podUID), "container": .string(containerName),
                    "failureThreshold": .stringConvertible(config.failureThreshold),
                ])
            // M4: Emit Unhealthy event for liveness probe failure
            await eventCallback(
                "Liveness", "Unhealthy",
                "Liveness probe failed for container \(containerName) after \(config.failureThreshold) consecutive failures")
            // L3: Emit Killing event before triggering restart
            await eventCallback(
                "Liveness", "Killing",
                "Container \(containerName) failed liveness probe, will be restarted")
            await restarter?.restartContainer(podUID: podUID, containerName: containerName)

        case .readiness:
            logger.info(
                "probe: readiness not ready",
                metadata: [
                    "pod": .string(podUID), "container": .string(containerName),
                    "failureThreshold": .stringConvertible(config.failureThreshold),
                ])
            // M4: Emit Unhealthy event for readiness probe failure
            await eventCallback(
                "Readiness", "Unhealthy",
                "Readiness probe failed for container \(containerName)")
            await readinessCallback(false)
        }
    }

    // MARK: - Probe execution

    private func executeProbe(spec: ProbeSpec, timeoutSeconds: Int) async -> Bool {
        // Triage toggle: when probes are disabled, skip startExec and always return success.
        if Self.probesDisabled { return true }

        // M14: httpGet / tcpSocket are exec'd inside the target container (VM netns).
        let command: [String]
        switch spec {
        case .exec(let cmd):
            command = cmd
        case .httpGet(let host, let port, let path, let scheme, let headers):
            command = ProbeRunner.httpGetProbeCommand(
                host: host, port: port, path: path,
                scheme: scheme, headers: headers,
                timeoutSeconds: timeoutSeconds)
        case .tcpSocket(let host, let port):
            command = ProbeRunner.tcpSocketProbeCommand(
                host: host, port: port,
                timeoutSeconds: timeoutSeconds)
        }
        return await executeExecProbe(command: command, timeoutSeconds: timeoutSeconds)
    }

    // MARK: - exec probe

    /// Single-shot exec probe attempt.
    /// Returns:
    ///   - `.some(true)`  — exit code 0
    ///   - `.some(false)` — non-zero exit code, or timeout (definitive failure)
    ///   - `nil`          — stream closed before an exit code arrived (inconclusive; not a definitive failure)
    private func executeExecProbeOnce(command: [String], timeoutSeconds: Int) async -> Bool? {
        let params = ExecParams(
            containerName: containerName,
            command: command,
            tty: false,
            stdin: false,
            stdout: true,
            stderr: true
        )
        let sessionOrNil: (any ExecSession)?
        do {
            sessionOrNil = try await execRunner.startExec(podUID: podUID, params: params)
        } catch {
            logger.debug(
                "probe exec: startExec error",
                metadata: [
                    "pod": .string(podUID), "container": .string(containerName),
                    "error": .string("\(error)"),
                ])
            return false
        }
        guard let session = sessionOrNil else {
            logger.debug(
                "probe exec: no session (shim not found)",
                metadata: ["pod": .string(podUID), "container": .string(containerName)])
            return false
        }

        // Wait for the exit code with a timeout.
        // The task group element type is Bool? so the stream-close path can return nil.
        let result = await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                for await event in session.serverEvents {
                    if case .exitCode(let code) = event {
                        return code == 0
                    }
                }
                // Stream closed without delivering an exit code — inconclusive.
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                // Timeout is a definitive failure (false), not inconclusive.
                return .some(false)
            }
            // group.next() returns Bool?? here; ?? nil collapses the outer Optional.
            let result = await group.next() ?? nil
            group.cancelAll()
            await session.cancel()
            return result
        }
        return result
    }

    /// Exec probe with one retry on inconclusive stream-close.
    /// Returns true on double-nil (two consecutive stream-closes) to avoid false-negative kills.
    private func executeExecProbe(command: [String], timeoutSeconds: Int) async -> Bool {
        if let result = await executeExecProbeOnce(command: command, timeoutSeconds: timeoutSeconds) {
            return result
        }
        // First attempt was inconclusive (stream closed before exit code). Retry once.
        logger.debug(
            "probe exec: stream closed without exit code, retrying",
            metadata: ["pod": .string(podUID), "container": .string(containerName)])
        if let result = await executeExecProbeOnce(command: command, timeoutSeconds: timeoutSeconds) {
            return result
        }
        // Double-nil: both attempts were inconclusive. Treat as success to avoid a false-negative
        // restart (a transient exec channel issue should not kill a healthy container).
        logger.debug(
            "probe exec: double inconclusive, treating as success to avoid false-negative kill",
            metadata: ["pod": .string(podUID), "container": .string(containerName)])
        return true
    }

    // MARK: - httpGet / tcpSocket probe command generation (M15: direct kanata-probe execve)

    /// Absolute path to the kanata-probe binary injected via virtiofs.
    /// Must match the destination on the shim-inject side.
    static let kanataProbePath = "/run/kanata/bin/kanata-probe"

    /// Generates the command array to run an httpGet probe inside the Pod's netns.
    ///
    /// Invokes the kanata-probe binary directly via execve. No quoting needed since sh is not used.
    /// HTTP status 200-399 is considered success.
    /// https skips TLS verification (--insecure), matching kubelet behavior.
    static func httpGetProbeCommand(
        host: String, port: Int, path: String, scheme: String,
        headers: [(String, String)], timeoutSeconds: Int
    ) -> [String] {
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        let lscheme = scheme.lowercased()
        let url = "\(lscheme)://\(host):\(port)\(normalizedPath)"

        var args = [kanataProbePath, "httpget", "--url", url, "--timeout", "\(timeoutSeconds)"]
        if lscheme == "https" {
            args.append("--insecure")
        }
        for (name, value) in headers {
            args.append("--header")
            args.append("\(name): \(value)")
        }
        return args
    }

    /// Generates the command array to run a tcpSocket probe inside the Pod's netns.
    ///
    /// Invokes the kanata-probe binary directly via execve. No quoting needed since sh is not used.
    static func tcpSocketProbeCommand(host: String, port: Int, timeoutSeconds: Int) -> [String] {
        [kanataProbePath, "tcp", "--host", host, "--port", "\(port)", "--timeout", "\(timeoutSeconds)"]
    }
}

// MARK: - PodProbeController

/// Manages the set of ProbeRunners per Pod. Owned by PodController.
actor PodProbeController {
    private var runners: [String: ProbeRunner] = [:]  // podUID → ProbeRunner

    func startProbes(
        for pod: core.v1.Pod,
        podUID: String,
        podIP: String,
        execRunner: any ExecRunner,
        restarter: (any ContainerRestarter)?,
        readinessCallback: @escaping @Sendable (String, String, Bool) async -> Void,
        eventCallback: @escaping @Sendable (String, String, String, String) async -> Void = { _, _, _, _ in },
        logger: Logger
    ) {
        stopProbes(podUID: podUID)

        guard let containers = pod.spec?.containers else { return }

        // Even when a Pod has multiple containers, readiness is the AND of all containers.
        // Create a per-container runner here; PodController aggregates them.
        var hasAnyProbe = false

        for container in containers {
            let containerName = container.name
            // Named ports (httpGet/tcpSocket port: "http") are resolved against container.ports.
            let containerPorts = container.ports

            var startupDef: (ProbeSpec, ProbeConfig)?
            var livenessDef: (ProbeSpec, ProbeConfig)?
            var readinessDef: (ProbeSpec, ProbeConfig)?

            if let probe = container.startupProbe,
                let spec = ProbeSpec.from(probe, podIP: podIP, containerPorts: containerPorts, logger: logger)
            {
                startupDef = (spec, ProbeConfig.from(probe))
                hasAnyProbe = true
            }
            if let probe = container.livenessProbe,
                let spec = ProbeSpec.from(probe, podIP: podIP, containerPorts: containerPorts, logger: logger)
            {
                livenessDef = (spec, ProbeConfig.from(probe))
                hasAnyProbe = true
            }
            if let probe = container.readinessProbe,
                let spec = ProbeSpec.from(probe, podIP: podIP, containerPorts: containerPorts, logger: logger)
            {
                readinessDef = (spec, ProbeConfig.from(probe))
                hasAnyProbe = true
            }

            guard startupDef != nil || livenessDef != nil || readinessDef != nil else { continue }

            let cName = containerName
            let uid = podUID
            let runner = ProbeRunner(
                podUID: podUID,
                containerName: containerName,
                podIP: podIP,
                execRunner: execRunner,
                restarter: restarter,
                readinessCallback: { ready in
                    await readinessCallback(uid, cName, ready)
                },
                eventCallback: { probeType, reason, message in
                    await eventCallback(uid, probeType, reason, message)
                },
                logger: logger
            )

            Task {
                await runner.start(
                    startup: startupDef,
                    liveness: livenessDef,
                    readiness: readinessDef
                )
            }

            runners["\(podUID)/\(containerName)"] = runner
        }

        if !hasAnyProbe {
            logger.debug(
                "PodProbeController: no probes defined",
                metadata: ["uid": .string(podUID)])
        }
    }

    func stopProbes(podUID: String) {
        let keys = runners.keys.filter { $0.hasPrefix("\(podUID)/") }
        for key in keys {
            let runner = runners.removeValue(forKey: key)
            Task { await runner?.stop() }
        }
    }
}
