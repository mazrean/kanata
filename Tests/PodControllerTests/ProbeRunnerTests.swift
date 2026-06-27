import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - FakeExecSession

/// An ExecSession that returns a pre-programmed exit code.
final class FakeExecSession: ExecSession, @unchecked Sendable {
    let serverEvents: AsyncStream<ExecServerEvent>
    private let continuation: AsyncStream<ExecServerEvent>.Continuation

    init(exitCode: Int32) {
        let (stream, cont) = AsyncStream<ExecServerEvent>.makeStream()
        self.serverEvents = stream
        self.continuation = cont
        cont.yield(.exitCode(exitCode))
        cont.finish()
    }

    func send(_ event: ExecClientEvent) async {}
    func cancel() async { continuation.finish() }
}

// MARK: - FakeExecRunner

/// An ExecRunner that returns a programmed exit code.
actor FakeExecRunner: ExecRunner {
    var exitCode: Int32
    var callCount: Int = 0

    init(exitCode: Int32 = 0) {
        self.exitCode = exitCode
    }

    func setExitCode(_ code: Int32) {
        self.exitCode = code
    }

    func startExec(podUID: String, params: ExecParams) async throws -> (any ExecSession)? {
        callCount += 1
        return FakeExecSession(exitCode: exitCode)
    }
}

// MARK: - FakeContainerRestarter

/// A ContainerRestarter that records restart calls.
actor FakeContainerRestarter: ContainerRestarter {
    var restartCalls: [(podUID: String, containerName: String)] = []

    func restartContainer(podUID: String, containerName: String) async {
        restartCalls.append((podUID: podUID, containerName: containerName))
    }
}

// MARK: - ProbeRunner Tests

@Suite("ProbeRunner")
struct ProbeRunnerTests {
    let logger = Logger(label: "test.probe")

    // MARK: - exec probe: success

    @Test("exec probe: exit 0 → success count incremented")
    func execProbeSuccess() async throws {
        let execRunner = FakeExecRunner(exitCode: 0)
        let restarter = FakeContainerRestarter()

        nonisolated(unsafe) var readinessUpdates: [Bool] = []
        let runner = ProbeRunner(
            podUID: "test-uid",
            containerName: "main",
            podIP: "192.168.1.1",
            execRunner: execRunner,
            restarter: restarter,
            readinessCallback: { ready in
                readinessUpdates.append(ready)
            },
            logger: logger
        )

        // Run a readiness probe with successThreshold=1 once
        let spec = ProbeSpec.exec(command: ["echo", "ok"])
        let config = ProbeConfig(
            initialDelaySeconds: 0,
            periodSeconds: 100,  // runs only once and stops
            timeoutSeconds: 5,
            successThreshold: 1,
            failureThreshold: 3
        )

        await runner.start(readiness: (spec: spec, config: config))

        // Poll until readiness becomes true (max 10 s: tolerates high load during parallel test execution)
        let execProbePollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < execProbePollDeadline {
            if readinessUpdates.last == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await runner.stop()

        // Confirm that readiness became true
        let callCount = await execRunner.callCount
        #expect(callCount >= 1)
        #expect(readinessUpdates.last == true)
    }

    // MARK: - exec probe: liveness restart when failureThreshold is reached

    @Test("liveness probe: restart triggered when failureThreshold is reached")
    func livenessFailureTriggerRestart() async throws {
        let execRunner = FakeExecRunner(exitCode: 1)  // always fails
        let restarter = FakeContainerRestarter()

        let runner = ProbeRunner(
            podUID: "test-uid",
            containerName: "main",
            podIP: "192.168.1.1",
            execRunner: execRunner,
            restarter: restarter,
            readinessCallback: { _ in },
            logger: logger
        )

        // Restart after 2 failures with failureThreshold=2
        let spec = ProbeSpec.exec(command: ["false"])
        let config = ProbeConfig(
            initialDelaySeconds: 0,
            periodSeconds: 0,  // repeat immediately
            timeoutSeconds: 1,
            successThreshold: 1,
            failureThreshold: 2
        )

        await runner.start(liveness: (spec: spec, config: config))

        // Poll until failureThreshold is reached and restart is called (max 10 s: tolerates high load during parallel test execution)
        let livenessPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < livenessPollDeadline {
            let count = await restarter.restartCalls.count
            if count >= 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await runner.stop()

        let restartCalls = await restarter.restartCalls
        #expect(restartCalls.count >= 1)
        #expect(restartCalls.first?.podUID == "test-uid")
        #expect(restartCalls.first?.containerName == "main")
    }

    // MARK: - liveness/readiness suppressed until startup succeeds

    @Test("startup probe: liveness is suppressed before startup succeeds")
    func startupSuppressesLiveness() async throws {
        // exec runner that always succeeds for startup; liveness would increment callCount if it ran.
        // Fail only on the first attempt to delay startup
        let startupRunner = FakeExecRunner(exitCode: 1)  // startup fails
        let restarter = FakeContainerRestarter()

        nonisolated(unsafe) var readinessTriggered = false
        let runner = ProbeRunner(
            podUID: "test-uid",
            containerName: "main",
            podIP: "192.168.1.1",
            execRunner: startupRunner,
            restarter: restarter,
            readinessCallback: { _ in
                readinessTriggered = true
            },
            logger: logger
        )

        let startupSpec = ProbeSpec.exec(command: ["check-startup"])
        let startupConfig = ProbeConfig(
            initialDelaySeconds: 0,
            periodSeconds: 10,  // runs only once
            timeoutSeconds: 1,
            successThreshold: 1,
            failureThreshold: 3  // tolerate up to 3 failures
        )
        let readinessSpec = ProbeSpec.exec(command: ["check-ready"])
        let readinessConfig = ProbeConfig(
            initialDelaySeconds: 0,
            periodSeconds: 0,
            timeoutSeconds: 1,
            successThreshold: 1,
            failureThreshold: 3
        )

        await runner.start(
            startup: (spec: startupSpec, config: startupConfig),
            readiness: (spec: readinessSpec, config: readinessConfig)
        )

        // Confirm that readiness was not called after a short wait (2 s to be safe: tolerates high load during parallel test execution)
        try await Task.sleep(for: .seconds(10))
        await runner.stop()

        // When startup has failed, readiness should not run
        #expect(!readinessTriggered)
    }

    // MARK: - readiness: recovery after failure

    @Test("readiness probe: failure then success transitions NotReady → Ready")
    func readinessRecovery() async throws {
        let execRunner = FakeExecRunner(exitCode: 1)  // fails initially

        nonisolated(unsafe) var readinessUpdates: [Bool] = []
        let runner = ProbeRunner(
            podUID: "test-uid",
            containerName: "main",
            podIP: "192.168.1.1",
            execRunner: execRunner,
            restarter: nil,
            readinessCallback: { ready in
                readinessUpdates.append(ready)
            },
            logger: logger
        )

        let spec = ProbeSpec.exec(command: ["check"])
        let config = ProbeConfig(
            initialDelaySeconds: 0,
            periodSeconds: 0,
            timeoutSeconds: 1,
            successThreshold: 1,
            failureThreshold: 1  // NotReady after just 1 failure
        )

        await runner.start(readiness: (spec: spec, config: config))

        // Poll until a failure makes it NotReady (max 10 s: tolerates high load during parallel test execution)
        let notReadyPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < notReadyPollDeadline {
            if readinessUpdates.contains(false) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Switch to success
        await execRunner.setExitCode(0)
        // Poll until recovery makes it Ready again (max 10 s)
        let recoveryPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < recoveryPollDeadline {
            if readinessUpdates.last == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await runner.stop()

        #expect(readinessUpdates.contains(false))
        #expect(readinessUpdates.contains(true))
        // Should be Ready at the end
        #expect(readinessUpdates.last == true)
    }

    // MARK: - ProbeConfig default values

    @Test("ProbeConfig: default values match K8s spec")
    func probeConfigDefaults() {
        let probe = core.v1.Probe()
        // Use default values only
        let config = ProbeConfig.from(probe)

        #expect(config.initialDelaySeconds == 0)
        #expect(config.periodSeconds == 10)
        #expect(config.timeoutSeconds == 1)
        #expect(config.successThreshold == 1)
        #expect(config.failureThreshold == 3)
    }

    // MARK: - M15: kanata-probe execve direct command generation

    @Test("httpGet probe command: generates kanata-probe httpget in execve form")
    func httpGetCommandBasic() {
        let cmd = ProbeRunner.httpGetProbeCommand(
            host: "192.168.200.5", port: 8080, path: "/healthz",
            scheme: "http", headers: [], timeoutSeconds: 3
        )
        #expect(cmd[0] == ProbeRunner.kanataProbePath)
        #expect(cmd[1] == "httpget")
        #expect(cmd.contains("--url"))
        #expect(cmd.contains("http://192.168.200.5:8080/healthz"))
        #expect(cmd.contains("--timeout"))
        #expect(cmd.contains("3"))
        // --insecure should not be present for http
        #expect(!cmd.contains("--insecure"))
        // should not go through sh
        #expect(!cmd.contains("sh"))
    }

    @Test("httpGet probe command: --insecure added for https")
    func httpGetCommandTLSSkip() {
        let cmd = ProbeRunner.httpGetProbeCommand(
            host: "10.0.0.1", port: 443, path: "/", scheme: "HTTPS",
            headers: [], timeoutSeconds: 1
        )
        #expect(cmd[0] == ProbeRunner.kanataProbePath)
        #expect(cmd.contains("https://10.0.0.1:443/"))
        #expect(cmd.contains("--insecure"))
    }

    @Test("httpGet probe command: httpHeaders passed as --header arguments")
    func httpGetCommandHeaders() {
        let cmd = ProbeRunner.httpGetProbeCommand(
            host: "h", port: 80, path: "/", scheme: "http",
            headers: [("X-Probe", "yes"), ("Host", "example.com")], timeoutSeconds: 1
        )
        // "K: V" format follows after --header
        guard let idx1 = cmd.firstIndex(of: "--header") else {
            Issue.record("--header not found in \(cmd)")
            return
        }
        #expect(cmd[idx1 + 1] == "X-Probe: yes")
        // second header
        let rest = cmd[(idx1 + 2)...]
        guard let idx2 = rest.firstIndex(of: "--header") else {
            Issue.record("second --header not found in \(cmd)")
            return
        }
        #expect(cmd[idx2 + 1] == "Host: example.com")
    }

    @Test("httpGet probe command: normalizes path even when leading slash is absent")
    func httpGetCommandPathNormalization() {
        let cmd = ProbeRunner.httpGetProbeCommand(
            host: "h", port: 80, path: "healthz", scheme: "http",
            headers: [], timeoutSeconds: 1
        )
        #expect(cmd.contains("http://h:80/healthz"))
    }

    @Test("tcpSocket probe command: generates kanata-probe tcp in execve form")
    func tcpSocketCommand() {
        let cmd = ProbeRunner.tcpSocketProbeCommand(host: "192.168.200.9", port: 6379, timeoutSeconds: 2)
        #expect(cmd[0] == ProbeRunner.kanataProbePath)
        #expect(cmd[1] == "tcp")
        #expect(cmd.contains("--host"))
        #expect(cmd.contains("192.168.200.9"))
        #expect(cmd.contains("--port"))
        #expect(cmd.contains("6379"))
        #expect(cmd.contains("--timeout"))
        #expect(cmd.contains("2"))
        // should not go through sh
        #expect(!cmd.contains("sh"))
    }
}
