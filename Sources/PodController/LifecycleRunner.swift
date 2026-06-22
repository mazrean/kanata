// LifecycleRunner.swift — postStart / preStop lifecycle hook execution
//
// Reuses the M14/M15 exec-in-VM-netns mechanism established by ProbeRunner:
//   - Pods run inside isolated VMs; the macOS host cannot reach podIP directly.
//   - exec/httpGet/tcpSocket hooks therefore run via ExecRunner.startExec inside the
//     target container (shares the VM root netns), just like probes.
//   - httpGet/tcpSocket invoke the kanata-probe binary injected via virtiofs (M15),
//     via ProbeRunner.httpGetProbeCommand / ProbeRunner.tcpSocketProbeCommand.
//   - sleep is host-side Task.sleep (no VM netns involvement).
//
// kubelet semantics (target 1.36):
//   postStart — fires right after container create, concurrent with entrypoint.
//               Container is NOT reported Running until the hook completes (blocking).
//               On failure → FailedPostStartHook event, kill+restart.
//   preStop   — fires before SIGTERM. Bounded by terminationGracePeriodSeconds total
//               budget. On overrun kubelet grants +2s then SIGKILL.
//               Failures are logged/evented; preStop never blocks termination.
//
// D-timeout(postStart): kubelet itself has no postStart timeout, but an unbounded
//   block would wedge the reconcile loop (see fd-leak/wedge history in QA findings).
//   DELIBERATE DEVIATION: callers pass a defensive 120s ceiling for postStart;
//   on timeout the hook is treated as a failure.
//
// D-fd-safety: every exec path MUST await session.cancel() on ALL exit paths
//   (success, failure, timeout, task cancellation). A leaked session fd previously
//   wedged entire clusters. See ProbeRunner.executeExecProbe for the pattern.

import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeModel

// MARK: - LifecycleHook

/// One lifecycle hook handler, converted from core.v1.LifecycleHandler.
enum LifecycleHook: Sendable {
    case exec(command: [String])
    case httpGet(host: String, port: Int, path: String, scheme: String, headers: [(String, String)])
    case tcpSocket(host: String, port: Int)
    case sleep(seconds: Int)

    /// Converts from a SwiftkubeModel `core.v1.LifecycleHandler`.
    /// Returns nil if no recognized/non-empty handler is present.
    /// Precedence: exec > httpGet > tcpSocket > sleep.
    /// podIP is the default host for httpGet/tcpSocket when host is empty.
    /// containerPorts is the container's declared ports, used to resolve named ports and to
    /// derive the fallback port (first declared port, else 80). `logger`, when provided, warns
    /// on an unresolvable named port before falling back.
    static func from(_ h: core.v1.LifecycleHandler, podIP: String,
                     containerPorts: [core.v1.ContainerPort]?, logger: Logger? = nil) -> LifecycleHook? {
        if let exec = h.exec {
            let cmd = exec.command ?? []
            guard !cmd.isEmpty else { return nil }
            return .exec(command: cmd)
        }
        if let http = h.httpGet {
            let host = (http.host.flatMap { $0.isEmpty ? nil : $0 }) ?? podIP
            let port = resolvePort(http.port, containerPorts: containerPorts, kind: "httpGet", logger: logger)
            let path = http.path ?? "/"
            let scheme = (http.scheme ?? "HTTP").lowercased()
            let hdrs = (http.httpHeaders ?? []).map { ($0.name, $0.value) }
            return .httpGet(host: host, port: port, path: path, scheme: scheme, headers: hdrs)
        }
        if let tcp = h.tcpSocket {
            let host = (tcp.host.flatMap { $0.isEmpty ? nil : $0 }) ?? podIP
            let port = resolvePort(tcp.port, containerPorts: containerPorts, kind: "tcpSocket", logger: logger)
            return .tcpSocket(host: host, port: port)
        }
        if let sleepAction = h.sleep {
            return .sleep(seconds: Int(sleepAction.seconds))
        }
        return nil
    }

    /// Resolves a hook port via NamedPortResolver, falling back to the first declared
    /// containerPort (else 80) when a named port cannot be matched. Warns on an unresolved name.
    private static func resolvePort(_ port: IntOrString, containerPorts: [core.v1.ContainerPort]?,
                                    kind: String, logger: Logger?) -> Int {
        if let resolved = NamedPortResolver.resolve(port, containerPorts: containerPorts) {
            return resolved
        }
        let fallback = containerPorts?.first.map { Int($0.containerPort) } ?? 80
        logger?.warning("lifecycle: unresolved named port, falling back",
                        metadata: ["kind": .string(kind), "fallbackPort": .stringConvertible(fallback)])
        return fallback
    }
}

// MARK: - LifecycleRunner

/// Executes lifecycle hooks for a pod's containers. Pure: no events, no apiserver writes.
/// Callers own event emission (FailedPostStartHook / FailedPreStopHook) and restart/fail
/// decisions. This keeps LifecycleRunner unit-testable without event mocks.
struct LifecycleRunner: Sendable {
    let execRunner: any ExecRunner
    let logger: Logger

    init(execRunner: any ExecRunner, logger: Logger) {
        self.execRunner = execRunner
        self.logger = logger
    }

    // MARK: - postStart

    /// Runs each container's postStart hook sequentially, awaited (blocking).
    /// Returns the first failure (container name + human message) for FailedPostStartHook,
    /// or nil if all hooks succeeded / none defined.
    /// Each hook is bounded by a 120s defensive ceiling (D-timeout(postStart)).
    func runPostStart(pod: core.v1.Pod, podUID: String, podIP: String)
        async -> (container: String, message: String)?
    {
        for container in pod.spec?.containers ?? [] {
            guard let handler = container.lifecycle?.postStart else { continue }
            guard let hook = LifecycleHook.from(handler, podIP: podIP,
                                                containerPorts: container.ports, logger: logger) else {
                logger.debug("lifecycle: postStart handler unrecognized or empty, skipping",
                             metadata: ["pod": .string(podUID), "container": .string(container.name)])
                continue
            }

            logger.debug("lifecycle: running postStart hook",
                         metadata: ["pod": .string(podUID), "container": .string(container.name)])

            let ok = await executeHook(hook, podUID: podUID, containerName: container.name,
                                       timeout: .seconds(120))
            if !ok {
                let msg = "hook execution failed or timed out (120s ceiling)"
                logger.warning("lifecycle: postStart failed",
                               metadata: ["pod": .string(podUID), "container": .string(container.name)])
                return (container: container.name, message: msg)
            }

            logger.debug("lifecycle: postStart hook succeeded",
                         metadata: ["pod": .string(podUID), "container": .string(container.name)])
        }
        return nil
    }

    // MARK: - preStop

    /// Runs each container's preStop hook concurrently, bounded by `budget` (+2s allowance).
    /// Best-effort: returns per-container failures for FailedPreStopHook events.
    /// Returns (failures, elapsed) so the caller can compute remaining stopPod budget.
    /// Never throws.
    func runPreStop(pod: core.v1.Pod, podUID: String, podIP: String, budget: Duration)
        async -> (failures: [(container: String, message: String)], elapsed: Duration)
    {
        let clock = ContinuousClock()
        let start = clock.now

        // Collect containers that have a preStop hook and a resolvable LifecycleHook.
        struct ContainerHook: Sendable {
            let name: String
            let hook: LifecycleHook
        }
        var toRun: [ContainerHook] = []
        for container in pod.spec?.containers ?? [] {
            guard let handler = container.lifecycle?.preStop else { continue }
            guard let hook = LifecycleHook.from(handler, podIP: podIP,
                                                containerPorts: container.ports, logger: logger) else {
                logger.debug("lifecycle: preStop handler unrecognized or empty, skipping",
                             metadata: ["pod": .string(podUID), "container": .string(container.name)])
                continue
            }
            toRun.append(ContainerHook(name: container.name, hook: hook))
        }

        guard !toRun.isEmpty else {
            return (failures: [], elapsed: clock.now - start)
        }

        var failures: [(container: String, message: String)] = []

        await withTaskGroup(of: (container: String, message: String)?.self) { group in
            for item in toRun {
                let cName = item.name
                let hook = item.hook
                // +2s allowance per kubelet spec for exec/httpGet/tcpSocket preStop overrun.
                // sleep has no external process to reap, so clamp to budget exactly.
                let hookTimeout: Duration
                if case .sleep = hook {
                    hookTimeout = budget
                } else {
                    hookTimeout = budget + .seconds(2)
                }
                group.addTask {
                    let ok = await self.executeHook(hook, podUID: podUID, containerName: cName,
                                                    timeout: hookTimeout)
                    if !ok {
                        return (container: cName, message: "hook execution failed or timed out")
                    }
                    return nil
                }
            }
            for await result in group {
                if let failure = result {
                    failures.append(failure)
                }
            }
        }

        let elapsed = clock.now - start
        return (failures: failures, elapsed: elapsed)
    }

    // MARK: - executeHook

    /// Executes one lifecycle hook. Returns true on success.
    ///
    /// exec/httpGet/tcpSocket: build the command array and run via ExecRunner.startExec
    /// into the container (VM netns). Exit code 0 = success.
    /// sleep: host-side Task.sleep clamped to `timeout` if set. Always returns true.
    ///
    /// `timeout` nil = wait indefinitely (callers must not pass nil for postStart — use 120s).
    ///
    /// CRITICAL fd-safety: mirrors ProbeRunner.executeExecProbe — uses withTaskGroup with
    /// one task draining session.serverEvents for .exitCode and one timeout task.
    /// group.cancelAll() and await session.cancel() are called on EVERY exit path
    /// (success, failure, timeout). A leaked session fd previously wedged entire clusters.
    func executeHook(_ hook: LifecycleHook, podUID: String, containerName: String, timeout: Duration?)
        async -> Bool
    {
        switch hook {
        case .sleep(let seconds):
            let sleepDuration: Duration
            if let cap = timeout {
                sleepDuration = min(.seconds(seconds), cap)
            } else {
                sleepDuration = .seconds(seconds)
            }
            try? await Task.sleep(for: sleepDuration)
            return true

        case .exec(let command):
            return await executeExecHook(command: command, podUID: podUID, containerName: containerName,
                                         timeout: timeout)

        case .httpGet(let host, let port, let path, let scheme, let headers):
            // Derive a whole-second timeout for the kanata-probe binary.
            // Default to 1s if no timeout is set; cap at timeout when set.
            let timeoutSeconds: Int
            if let cap = timeout {
                // Use the full budget (in whole seconds, minimum 1) as the probe's own timeout.
                // The outer task-group timeout enforces the hard ceiling.
                timeoutSeconds = max(1, Int(cap.components.seconds))
            } else {
                timeoutSeconds = 1
            }
            let command = ProbeRunner.httpGetProbeCommand(host: host, port: port, path: path,
                                                          scheme: scheme, headers: headers,
                                                          timeoutSeconds: timeoutSeconds)
            return await executeExecHook(command: command, podUID: podUID, containerName: containerName,
                                         timeout: timeout)

        case .tcpSocket(let host, let port):
            let timeoutSeconds: Int
            if let cap = timeout {
                timeoutSeconds = max(1, Int(cap.components.seconds))
            } else {
                timeoutSeconds = 1
            }
            let command = ProbeRunner.tcpSocketProbeCommand(host: host, port: port,
                                                            timeoutSeconds: timeoutSeconds)
            return await executeExecHook(command: command, podUID: podUID, containerName: containerName,
                                         timeout: timeout)
        }
    }

    // MARK: - Internal exec dispatch

    /// Starts an exec session and waits for exit code 0, bounded by `timeout`.
    /// Guarantees session.cancel() on all exit paths (success, failure, timeout).
    private func executeExecHook(command: [String], podUID: String, containerName: String,
                                  timeout: Duration?) async -> Bool
    {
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
            logger.debug("lifecycle exec: startExec error",
                         metadata: ["pod": .string(podUID), "container": .string(containerName),
                                    "error": .string("\(error)")])
            return false
        }
        guard let session = sessionOrNil else {
            logger.debug("lifecycle exec: no session (shim not found)",
                         metadata: ["pod": .string(podUID), "container": .string(containerName)])
            return false
        }

        // D-fd-safety: use withTaskGroup so group.cancelAll() + session.cancel() fire on every path.
        let result = await withTaskGroup(of: Bool.self) { group in
            // Task 1: drain serverEvents for the exit code
            group.addTask {
                for await event in session.serverEvents {
                    if case .exitCode(let code) = event {
                        return code == 0
                    }
                }
                return false
            }

            // Task 2: optional timeout watchdog
            group.addTask {
                if let t = timeout {
                    try? await Task.sleep(for: t)
                } else {
                    // No timeout: suspend forever until the event-drain task finishes.
                    // This task will be cancelled by group.cancelAll() after the first task returns.
                    try? await Task.sleep(for: .seconds(Int.max))
                }
                return false
            }

            let r = await group.next() ?? false
            group.cancelAll()
            await session.cancel()
            return r
        }

        return result
    }
}
