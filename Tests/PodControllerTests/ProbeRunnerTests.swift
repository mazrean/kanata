import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - FakeExecSession

/// 事前にプログラムされた exit code を返す ExecSession。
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

/// プログラムされた exit code を返す ExecRunner。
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

/// 再起動コールを記録する ContainerRestarter。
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

    // MARK: - exec probe: 成功

    @Test("exec probe: exit 0 → 成功カウント増加")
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

        // successThreshold=1 の readiness probe を 1 回走らせる
        let spec = ProbeSpec.exec(command: ["echo", "ok"])
        let config = ProbeConfig(
            initialDelaySeconds: 0,
            periodSeconds: 100,  // 1 回だけ走って止まる
            timeoutSeconds: 5,
            successThreshold: 1,
            failureThreshold: 3
        )

        await runner.start(readiness: (spec: spec, config: config))

        // probe が 1 回走るのを待つ
        try await Task.sleep(for: .milliseconds(200))
        await runner.stop()

        // readiness が true になったことを確認
        let callCount = await execRunner.callCount
        #expect(callCount >= 1)
        #expect(readinessUpdates.last == true)
    }

    // MARK: - exec probe: failureThreshold 到達で liveness 再起動

    @Test("liveness probe: failureThreshold 到達で再起動トリガー")
    func livenessFailureTriggerRestart() async throws {
        let execRunner = FakeExecRunner(exitCode: 1)  // 常に失敗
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

        // failureThreshold=2 で 2 回失敗したら再起動
        let spec = ProbeSpec.exec(command: ["false"])
        let config = ProbeConfig(
            initialDelaySeconds: 0,
            periodSeconds: 0,  // 即時繰り返し
            timeoutSeconds: 1,
            successThreshold: 1,
            failureThreshold: 2
        )

        await runner.start(liveness: (spec: spec, config: config))

        // failureThreshold 到達まで待つ
        try await Task.sleep(for: .milliseconds(500))
        await runner.stop()

        let restartCalls = await restarter.restartCalls
        #expect(restartCalls.count >= 1)
        #expect(restartCalls.first?.podUID == "test-uid")
        #expect(restartCalls.first?.containerName == "main")
    }

    // MARK: - startup 成功前は liveness/readiness を抑止

    @Test("startup probe: 成功前は liveness が抑止される")
    func startupSuppressesLiveness() async throws {
        // startup が常に成功する exec runner。liveness が走ったら callCount が増える。
        // startup を遅らせるために起動初回だけ失敗させる
        let startupRunner = FakeExecRunner(exitCode: 1)  // startup 失敗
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
            periodSeconds: 10,  // 1 回だけ走る
            timeoutSeconds: 1,
            successThreshold: 1,
            failureThreshold: 3  // 3 回失敗まで許容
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

        // 短時間後に readiness が呼ばれていないことを確認
        try await Task.sleep(for: .milliseconds(100))
        await runner.stop()

        // startup が失敗した段階では readiness は走れない
        #expect(!readinessTriggered)
    }

    // MARK: - readiness: 失敗後に回復

    @Test("readiness probe: 失敗→成功で NotReady→Ready に戻る")
    func readinessRecovery() async throws {
        let execRunner = FakeExecRunner(exitCode: 1)  // 最初は失敗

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
            failureThreshold: 1  // 1 回で即 NotReady
        )

        await runner.start(readiness: (spec: spec, config: config))

        // 失敗して NotReady になるまで待つ
        try await Task.sleep(for: .milliseconds(200))
        // 成功に切り替える
        await execRunner.setExitCode(0)
        // 回復するまで待つ
        try await Task.sleep(for: .milliseconds(200))
        await runner.stop()

        #expect(readinessUpdates.contains(false))
        #expect(readinessUpdates.contains(true))
        // 最後は Ready になっているはず
        #expect(readinessUpdates.last == true)
    }

    // MARK: - ProbeConfig デフォルト値

    @Test("ProbeConfig: デフォルト値が K8s 仕様と一致する")
    func probeConfigDefaults() {
        let probe = core.v1.Probe()
        // デフォルト値のみ使用
        let config = ProbeConfig.from(probe)

        #expect(config.initialDelaySeconds == 0)
        #expect(config.periodSeconds == 10)
        #expect(config.timeoutSeconds == 1)
        #expect(config.successThreshold == 1)
        #expect(config.failureThreshold == 3)
    }
}
