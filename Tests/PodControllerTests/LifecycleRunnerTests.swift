// LifecycleRunnerTests.swift — swift-testing unit tests for LifecycleRunner
//
// Fakes: uses the FakeExecSession / FakeExecRunner types defined in ProbeRunnerTests.swift
// (same test target, internal access).  For tests that need to capture ExecParams or suppress
// exit-code delivery (timeout path), locally defined variants are used with distinct names:
//   LifecycleFakeExecSession  — configurable: either yields exitCode immediately or never
//   LifecycleFakeExecRunner   — records all (podUID, ExecParams) pairs; configurable exitCode

import Foundation
import KanataCore
import Logging
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - LifecycleFakeExecSession

/// An ExecSession that either:
///  - yields a pre-programmed exit code and finishes  (hangForever == false), or
///  - never yields anything, simulating a hung process (hangForever == true).
final class LifecycleFakeExecSession: ExecSession, @unchecked Sendable {
    let serverEvents: AsyncStream<ExecServerEvent>
    private let continuation: AsyncStream<ExecServerEvent>.Continuation

    init(exitCode: Int32) {
        let (stream, cont) = AsyncStream<ExecServerEvent>.makeStream()
        self.serverEvents = stream
        self.continuation = cont
        cont.yield(.exitCode(exitCode))
        cont.finish()
    }

    /// Creates a session that never yields an exit code — models a hung process.
    init(hangForever _: Bool) {
        let (stream, cont) = AsyncStream<ExecServerEvent>.makeStream()
        self.serverEvents = stream
        self.continuation = cont
        // hang: do NOT yield or finish — continuation is retained so the stream stays open
    }

    func send(_ event: ExecClientEvent) async {}
    func cancel() async { continuation.finish() }
}

// MARK: - LifecycleFakeExecRunner

/// An ExecRunner that records every call and returns a configurable session.
actor LifecycleFakeExecRunner: ExecRunner {
    struct Call: Sendable {
        let podUID: String
        let params: ExecParams
    }

    private(set) var calls: [Call] = []
    var exitCode: Int32
    var hangForever: Bool

    init(exitCode: Int32 = 0, hangForever: Bool = false) {
        self.exitCode = exitCode
        self.hangForever = hangForever
    }

    func setExitCode(_ code: Int32) { exitCode = code }
    func setHangForever(_ hang: Bool) { hangForever = hang }

    var callCount: Int { calls.count }

    func startExec(podUID: String, params: ExecParams) async throws -> (any ExecSession)? {
        calls.append(Call(podUID: podUID, params: params))
        if hangForever {
            return LifecycleFakeExecSession(hangForever: true)
        }
        return LifecycleFakeExecSession(exitCode: exitCode)
    }
}

// MARK: - Pod fixture helpers

/// Builds a minimal core.v1.Pod with the given containers.
private func makePod(
    name: String = "test-pod",
    namespace: String = "default",
    uid: String = "test-uid",
    containers: [core.v1.Container]
) -> core.v1.Pod {
    core.v1.Pod(
        metadata: meta.v1.ObjectMeta(name: name, namespace: namespace, uid: uid),
        spec: core.v1.PodSpec(containers: containers, nodeName: "kanata-test")
    )
}

/// Builds a container with a postStart exec hook.
private func containerWithPostStartExec(
    name: String,
    command: [String]
) -> core.v1.Container {
    let handler = core.v1.LifecycleHandler(
        exec: core.v1.ExecAction(command: command)
    )
    return core.v1.Container(
        image: "nginx:alpine",
        lifecycle: core.v1.Lifecycle(postStart: handler),
        name: name
    )
}

/// Builds a container with a preStop exec hook.
private func containerWithPreStopExec(
    name: String,
    command: [String]
) -> core.v1.Container {
    let handler = core.v1.LifecycleHandler(
        exec: core.v1.ExecAction(command: command)
    )
    return core.v1.Container(
        image: "nginx:alpine",
        lifecycle: core.v1.Lifecycle(preStop: handler),
        name: name
    )
}

/// Builds a container with a postStart sleep hook.
private func containerWithPostStartSleep(name: String, seconds: Int64) -> core.v1.Container {
    let handler = core.v1.LifecycleHandler(
        sleep: core.v1.SleepAction(seconds: seconds)
    )
    return core.v1.Container(
        image: "nginx:alpine",
        lifecycle: core.v1.Lifecycle(postStart: handler),
        name: name
    )
}

/// Builds a container with a postStart httpGet hook.
private func containerWithPostStartHttpGet(
    name: String,
    host: String = "",
    port: IntOrString,
    path: String = "/healthz",
    scheme: String = "HTTP"
) -> core.v1.Container {
    let handler = core.v1.LifecycleHandler(
        httpGet: core.v1.HTTPGetAction(host: host, path: path, port: port, scheme: scheme)
    )
    return core.v1.Container(
        image: "nginx:alpine",
        lifecycle: core.v1.Lifecycle(postStart: handler),
        name: name
    )
}

/// Builds a container with a postStart tcpSocket hook.
private func containerWithPostStartTcpSocket(
    name: String,
    host: String = "",
    port: IntOrString
) -> core.v1.Container {
    let handler = core.v1.LifecycleHandler(
        tcpSocket: core.v1.TCPSocketAction(host: host, port: port)
    )
    return core.v1.Container(
        image: "nginx:alpine",
        lifecycle: core.v1.Lifecycle(postStart: handler),
        name: name
    )
}

// MARK: - LifecycleRunnerTests

@Suite("LifecycleRunner")
struct LifecycleRunnerTests {
    let logger = Logger(label: "test.lifecycle")

    // MARK: (1) postStart exec exit0 → returns nil (success)

    @Test("postStart exec: exit 0 → runPostStart returns nil")
    func postStartExecSuccess() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            containerWithPostStartExec(name: "main", command: ["echo", "ok"])
        ])
        let result = await runner.runPostStart(pod: pod, podUID: "uid1", podIP: "10.0.0.5")

        #expect(result == nil)
        let count = await execRunner.callCount
        #expect(count == 1)
    }

    // MARK: (2) postStart exec exit1 → returns (container, message)

    @Test("postStart exec: exit 1 → runPostStart returns failure tuple")
    func postStartExecFailure() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 1)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            containerWithPostStartExec(name: "app", command: ["false"])
        ])
        let result = await runner.runPostStart(pod: pod, podUID: "uid2", podIP: "10.0.0.6")

        #expect(result != nil)
        #expect(result?.container == "app")
        let message = result?.message ?? ""
        #expect(!message.isEmpty)
    }

    // MARK: (3) sleep handler → success, NO exec call made

    @Test("postStart sleep: succeeds without any exec call")
    func postStartSleepNoExec() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            containerWithPostStartSleep(name: "main", seconds: 0)
        ])
        let result = await runner.runPostStart(pod: pod, podUID: "uid3", podIP: "10.0.0.7")

        #expect(result == nil)
        let count = await execRunner.callCount
        #expect(count == 0)
    }

    // MARK: (4) runPreStop runs hooks and surfaces failures, elapsed ≥ 0

    @Test("preStop exec: failures are surfaced and elapsed is non-negative")
    func preStopExecFailureSurfaced() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 1)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            containerWithPreStopExec(name: "sidecar", command: ["/cleanup.sh"])
        ])
        let (failures, elapsed) = await runner.runPreStop(
            pod: pod, podUID: "uid4", podIP: "10.0.0.8", budget: .seconds(5)
        )

        #expect(failures.count == 1)
        #expect(failures.first?.container == "sidecar")
        #expect(elapsed >= .zero)
    }

    @Test("preStop exec: exit 0 → no failures, elapsed non-negative")
    func preStopExecSuccess() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            containerWithPreStopExec(name: "main", command: ["echo", "bye"])
        ])
        let (failures, elapsed) = await runner.runPreStop(
            pod: pod, podUID: "uid5", podIP: "10.0.0.9", budget: .seconds(5)
        )

        #expect(failures.isEmpty)
        #expect(elapsed >= .zero)
    }

    // MARK: (5) executeHook timeout path: session never yields → returns false promptly

    @Test("executeHook timeout: hung session returns false within deadline")
    func executeHookTimeout() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0, hangForever: true)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let start = ContinuousClock().now
        let result = await runner.executeHook(
            .exec(command: ["/slow-script.sh"]),
            podUID: "uid6",
            containerName: "main",
            timeout: .milliseconds(200)
        )
        let elapsed = ContinuousClock().now - start

        #expect(result == false)
        // Should resolve promptly — well under 5 seconds even under heavy load
        #expect(elapsed < .seconds(5))
    }

    // MARK: (6a) httpGet hook → captured command contains kanata-probe + "httpget" + url

    @Test("executeHook httpGet: captured command contains kanata-probe path, 'httpget', and url")
    func executeHookHttpGet() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let result = await runner.executeHook(
            .httpGet(host: "192.168.1.10", port: 8080, path: "/health", scheme: "http", headers: []),
            podUID: "uid7",
            containerName: "web",
            timeout: .seconds(5)
        )

        #expect(result == true)
        let calls = await execRunner.calls
        #expect(calls.count == 1)
        let cmd = calls[0].params.command
        #expect(cmd[0] == ProbeRunner.kanataProbePath)
        #expect(cmd[1] == "httpget")
        #expect(cmd.contains("--url"))
        let urlPresent = cmd.contains(where: { $0.contains("192.168.1.10") && $0.contains("8080") && $0.contains("/health") })
        #expect(urlPresent)
    }

    // MARK: (6b) tcpSocket hook → captured command contains kanata-probe + "tcp"

    @Test("executeHook tcpSocket: captured command contains kanata-probe path and 'tcp'")
    func executeHookTcpSocket() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let result = await runner.executeHook(
            .tcpSocket(host: "10.0.0.20", port: 6379),
            podUID: "uid8",
            containerName: "redis",
            timeout: .seconds(5)
        )

        #expect(result == true)
        let calls = await execRunner.calls
        #expect(calls.count == 1)
        let cmd = calls[0].params.command
        #expect(cmd[0] == ProbeRunner.kanataProbePath)
        #expect(cmd[1] == "tcp")
        #expect(cmd.contains("--host"))
        #expect(cmd.contains("10.0.0.20"))
        #expect(cmd.contains("--port"))
        #expect(cmd.contains("6379"))
    }

    // MARK: (6c) httpGet hook via runPostStart: podIP used as host when container host is empty

    @Test("postStart httpGet: podIP used as host when handler host is empty")
    func postStartHttpGetUsesPodIP() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let port: IntOrString = 9090
        let pod = makePod(containers: [
            containerWithPostStartHttpGet(name: "svc", host: "", port: port, path: "/ready", scheme: "HTTP")
        ])
        let result = await runner.runPostStart(pod: pod, podUID: "uid9", podIP: "172.16.0.5")

        #expect(result == nil)
        let calls = await execRunner.calls
        #expect(calls.count == 1)
        let cmd = calls[0].params.command
        let urlPresent = cmd.contains(where: { $0.contains("172.16.0.5") && $0.contains("9090") })
        #expect(urlPresent)
    }

    // MARK: (7) multi-container postStart runs all containers' hooks

    @Test("postStart multi-container: hooks for all containers are invoked")
    func postStartMultiContainerAllInvoked() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            containerWithPostStartExec(name: "app", command: ["app-init"]),
            containerWithPostStartExec(name: "sidecar", command: ["sidecar-init"]),
            containerWithPostStartExec(name: "proxy", command: ["proxy-init"]),
        ])
        let result = await runner.runPostStart(pod: pod, podUID: "uid10", podIP: "10.1.0.1")

        #expect(result == nil)
        let count = await execRunner.callCount
        #expect(count == 3)
    }

    // MARK: (7b) multi-container postStart stops at first failure (sequential semantics)

    @Test("postStart multi-container: stops at first failure, subsequent containers skipped")
    func postStartMultiContainerStopsOnFirstFailure() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 1)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            containerWithPostStartExec(name: "first", command: ["fail"]),
            containerWithPostStartExec(name: "second", command: ["also-fail"]),
        ])
        let result = await runner.runPostStart(pod: pod, podUID: "uid11", podIP: "10.1.0.2")

        // First container failed → returns failure for "first"
        #expect(result?.container == "first")
        // Only one exec call: second container hook should NOT be reached
        let count = await execRunner.callCount
        #expect(count == 1)
    }

    // MARK: (8) pod with no lifecycle → zero exec calls, runPostStart returns nil

    @Test("pod with no lifecycle: runPostStart returns nil and makes no exec calls")
    func podWithNoLifecycle() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            core.v1.Container(image: "nginx:alpine", name: "nginx"),
            core.v1.Container(image: "busybox", name: "sidecar"),
        ])
        let result = await runner.runPostStart(pod: pod, podUID: "uid12", podIP: "10.2.0.1")

        #expect(result == nil)
        let count = await execRunner.callCount
        #expect(count == 0)
    }

    @Test("pod with no lifecycle: runPreStop returns empty failures and makes no exec calls")
    func podWithNoLifecyclePreStop() async {
        let execRunner = LifecycleFakeExecRunner(exitCode: 0)
        let runner = LifecycleRunner(execRunner: execRunner, logger: logger)

        let pod = makePod(containers: [
            core.v1.Container(image: "nginx:alpine", name: "nginx"),
        ])
        let (failures, _) = await runner.runPreStop(
            pod: pod, podUID: "uid13", podIP: "10.2.0.2", budget: .seconds(30)
        )

        #expect(failures.isEmpty)
        let count = await execRunner.callCount
        #expect(count == 0)
    }

    // MARK: LifecycleHook.from — unit tests for conversion logic

    @Test("LifecycleHook.from: exec precedence over httpGet")
    func lifecycleHookFromExecPrecedence() {
        let port: IntOrString = 80
        let handler = core.v1.LifecycleHandler(
            exec: core.v1.ExecAction(command: ["run"]),
            httpGet: core.v1.HTTPGetAction(path: "/", port: port, scheme: "HTTP")
        )
        let hook = LifecycleHook.from(handler, podIP: "10.0.0.1", containerPorts: nil)
        guard case .exec(let cmd) = hook else {
            Issue.record("Expected .exec, got \(String(describing: hook))")
            return
        }
        #expect(cmd == ["run"])
    }

    @Test("LifecycleHook.from: empty exec command → nil")
    func lifecycleHookFromEmptyExec() {
        let handler = core.v1.LifecycleHandler(
            exec: core.v1.ExecAction(command: [])
        )
        let hook = LifecycleHook.from(handler, podIP: "10.0.0.1", containerPorts: nil)
        #expect(hook == nil)
    }

    @Test("LifecycleHook.from: sleep action returns .sleep")
    func lifecycleHookFromSleep() {
        let handler = core.v1.LifecycleHandler(
            sleep: core.v1.SleepAction(seconds: 5)
        )
        let hook = LifecycleHook.from(handler, podIP: "10.0.0.1", containerPorts: nil)
        guard case .sleep(let seconds) = hook else {
            Issue.record("Expected .sleep, got \(String(describing: hook))")
            return
        }
        #expect(seconds == 5)
    }

    @Test("LifecycleHook.from: httpGet with empty host uses podIP")
    func lifecycleHookFromHttpGetDefaultsToPoIP() {
        let port: IntOrString = 8080
        let handler = core.v1.LifecycleHandler(
            httpGet: core.v1.HTTPGetAction(host: "", path: "/", port: port, scheme: "http")
        )
        let hook = LifecycleHook.from(handler, podIP: "192.168.10.1", containerPorts: nil)
        guard case .httpGet(let host, let hookPort, _, _, _) = hook else {
            Issue.record("Expected .httpGet, got \(String(describing: hook))")
            return
        }
        #expect(host == "192.168.10.1")
        #expect(hookPort == 8080)
    }

    @Test("LifecycleHook.from: tcpSocket with empty host uses podIP")
    func lifecycleHookFromTcpSocketDefaultsToPodIP() {
        let port: IntOrString = 6379
        let handler = core.v1.LifecycleHandler(
            tcpSocket: core.v1.TCPSocketAction(host: "", port: port)
        )
        let hook = LifecycleHook.from(handler, podIP: "192.168.10.2", containerPorts: nil)
        guard case .tcpSocket(let host, let hookPort) = hook else {
            Issue.record("Expected .tcpSocket, got \(String(describing: hook))")
            return
        }
        #expect(host == "192.168.10.2")
        #expect(hookPort == 6379)
    }
}
