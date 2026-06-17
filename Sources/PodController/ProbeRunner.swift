// ProbeRunner.swift — liveness / readiness / startup probe 実装
//
// K8s probe の種類:
//   - exec:      コンテナ内でコマンドを実行し exit code 0 で成功
//   - httpGet:   Pod の netns 内から host:port に HTTP GET し 200-399 で成功
//   - tcpSocket: Pod の netns 内から host:port に TCP 接続し、接続確立で成功
//
// M14: in-VM-netns probe
//   Pod は vmnet 上の独立 VM 内で動くため、macOS host から podIP へは直接到達できない
//   (ADR-0005: 非対称ルーティングで reply が戻らない)。したがって httpGet / tcpSocket は
//   host 側の URLSession / NWConnection ではなく、対象コンテナ内 (= VM root netns を共有)
//   で exec したシェルコマンドとして実行する。これにより exec probe と同じ in-VM 経路に統一する。
//   httpGet の https は kubelet と同様に TLS 検証をスキップする (--no-check-certificate / -k)。
//
// probe の種類:
//   - startup:   成功するまで liveness/readiness を抑止する
//   - liveness:  失敗すると コンテナを再起動する (ContainerRestarter 経由)
//   - readiness: 失敗すると Pod の Ready condition を False にする
//
// 各 probe の設定値:
//   initialDelaySeconds (デフォルト 0)
//   periodSeconds       (デフォルト 10)
//   timeoutSeconds      (デフォルト 1)
//   successThreshold    (デフォルト 1)
//   failureThreshold    (デフォルト 3)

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

/// probe の実行方法を定義する。SwiftkubeModel の Probe から変換する。
enum ProbeSpec: Sendable {
    case exec(command: [String])
    case httpGet(host: String, port: Int, path: String, scheme: String, headers: [(String, String)])
    case tcpSocket(host: String, port: Int)

    /// SwiftkubeModel の `core.v1.Probe` から変換する。podIP は httpGet/tcpSocket のデフォルトホスト。
    static func from(_ probe: core.v1.Probe, podIP: String, containerPort: Int?) -> ProbeSpec? {
        if let exec = probe.exec {
            let cmd = exec.command ?? []
            guard !cmd.isEmpty else { return nil }
            return .exec(command: cmd)
        }
        if let http = probe.httpGet {
            let host = (http.host.flatMap { $0.isEmpty ? nil : $0 }) ?? podIP
            let port: Int = intOrStringToInt(http.port) ?? (containerPort ?? 80)
            let path = http.path ?? "/"
            let scheme = (http.scheme ?? "HTTP").lowercased()
            let hdrs = (http.httpHeaders ?? []).map { ($0.name, $0.value) }
            return .httpGet(host: host, port: port, path: path, scheme: scheme, headers: hdrs)
        }
        if let tcp = probe.tcpSocket {
            let host = (tcp.host.flatMap { $0.isEmpty ? nil : $0 }) ?? podIP
            let port: Int = intOrStringToInt(tcp.port) ?? (containerPort ?? 80)
            return .tcpSocket(host: host, port: port)
        }
        return nil
    }
}

// MARK: - IntOrString helper

/// SwiftkubeModel の IntOrString を Int に変換する。
/// IntOrString は private な内部値を持つため、JSON encode 経由で文字列化する。
private func intOrStringToInt(_ value: IntOrString) -> Int? {
    guard let data = try? JSONEncoder().encode(value),
          let str = String(data: data, encoding: .utf8) else { return nil }
    // int の場合: "80"、string の場合: "\"http\""
    let trimmed = str.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    return Int(trimmed)
}

// MARK: - ProbeConfig

/// probe の閾値設定。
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

/// 1 probe の状態。スレッドセーフでない — ProbeRunner actor 内でのみ変更する。
struct ProbeState {
    var successCount: Int = 0
    var failureCount: Int = 0
    /// 直近の成功/失敗。nil は未実行。
    var lastSuccess: Bool? = nil
}

// MARK: - ProbeRunner

/// 1コンテナの全 probe を管理する actor。
/// PodController が Pod 起動後に作成し、停止時にキャンセルする。
actor ProbeRunner {
    private let podUID: String
    private let containerName: String
    private let podIP: String
    private let execRunner: any ExecRunner
    private let restarter: (any ContainerRestarter)?
    private let readinessCallback: @Sendable (Bool) async -> Void
    private let logger: Logger

    /// startup probe が通過したか。通過前は liveness/readiness を抑止する。
    private var startupPassed: Bool

    /// 現在実行中の Task ハンドル。cancel() で停止する。
    private var tasks: [Task<Void, Never>] = []

    init(
        podUID: String,
        containerName: String,
        podIP: String,
        execRunner: any ExecRunner,
        restarter: (any ContainerRestarter)?,
        readinessCallback: @escaping @Sendable (Bool) async -> Void,
        logger: Logger
    ) {
        self.podUID = podUID
        self.containerName = containerName
        self.podIP = podIP
        self.execRunner = execRunner
        self.restarter = restarter
        self.readinessCallback = readinessCallback
        self.logger = logger
        self.startupPassed = true  // startup probe がない場合は最初から通過済み
    }

    /// probe を開始する。同時に startup / liveness / readiness を追加できる。
    func start(
        startup: (spec: ProbeSpec, config: ProbeConfig)? = nil,
        liveness: (spec: ProbeSpec, config: ProbeConfig)? = nil,
        readiness: (spec: ProbeSpec, config: ProbeConfig)? = nil
    ) {
        if startup != nil {
            startupPassed = false
        }

        if let s = startup {
            let t: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.runLoop(type: .startup, spec: s.spec, config: s.config)
            }
            tasks.append(t)
        }
        if let l = liveness {
            let t: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.runLoop(type: .liveness, spec: l.spec, config: l.config)
            }
            tasks.append(t)
        }
        if let r = readiness {
            let t: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.runLoop(type: .readiness, spec: r.spec, config: r.config)
            }
            tasks.append(t)
        }
    }

    /// 全 probe を停止する。
    func stop() {
        for t in tasks { t.cancel() }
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
            // startup が通過するまで liveness/readiness を待機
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

                logger.debug("probe success",
                             metadata: ["pod": .string(podUID), "container": .string(containerName),
                                        "type": .string("\(type)"), "successCount": .stringConvertible(state.successCount)])

                if state.successCount >= config.successThreshold {
                    await handleSuccess(type: type, state: &state, config: config)
                }
            } else {
                state.successCount = 0
                state.failureCount += 1
                state.lastSuccess = false

                logger.debug("probe failure",
                             metadata: ["pod": .string(podUID), "container": .string(containerName),
                                        "type": .string("\(type)"), "failureCount": .stringConvertible(state.failureCount)])

                if state.failureCount >= config.failureThreshold {
                    await handleFailure(type: type, state: &state, config: config)
                    // liveness/startup 失敗後は再起動されるため、このループは終了
                    if type == .liveness || type == .startup { return }
                    // readiness 失敗後はカウントをリセットして継続
                    state.failureCount = 0
                }
            }

            // periodSeconds 待機
            try? await Task.sleep(for: .seconds(config.periodSeconds))
        }
    }

    private func handleSuccess(type: ProbeType, state: inout ProbeState, config: ProbeConfig) async {
        switch type {
        case .startup:
            logger.info("probe: startup passed",
                        metadata: ["pod": .string(podUID), "container": .string(containerName)])
            startupPassed = true
            // startup 成功後はカウントをリセット(再チェック不要)
            state.successCount = 0

        case .readiness:
            logger.info("probe: readiness ready",
                        metadata: ["pod": .string(podUID), "container": .string(containerName)])
            await readinessCallback(true)
            state.successCount = 0

        case .liveness:
            // liveness 成功は記録のみ
            state.successCount = 0
        }
    }

    private func handleFailure(type: ProbeType, state: inout ProbeState, config: ProbeConfig) async {
        switch type {
        case .startup:
            logger.warning("probe: startup failed (failureThreshold reached), triggering restart",
                           metadata: ["pod": .string(podUID), "container": .string(containerName),
                                      "failureThreshold": .stringConvertible(config.failureThreshold)])
            await restarter?.restartContainer(podUID: podUID, containerName: containerName)

        case .liveness:
            logger.warning("probe: liveness failed (failureThreshold reached), triggering restart",
                           metadata: ["pod": .string(podUID), "container": .string(containerName),
                                      "failureThreshold": .stringConvertible(config.failureThreshold)])
            await restarter?.restartContainer(podUID: podUID, containerName: containerName)

        case .readiness:
            logger.info("probe: readiness not ready",
                        metadata: ["pod": .string(podUID), "container": .string(containerName),
                                   "failureThreshold": .stringConvertible(config.failureThreshold)])
            await readinessCallback(false)
        }
    }

    // MARK: - Probe execution

    private func executeProbe(spec: ProbeSpec, timeoutSeconds: Int) async -> Bool {
        // M14: httpGet / tcpSocket は対象コンテナ内 (VM netns) で exec する。
        let command: [String]
        switch spec {
        case .exec(let cmd):
            command = cmd
        case .httpGet(let host, let port, let path, let scheme, let headers):
            command = ProbeRunner.httpGetProbeCommand(host: host, port: port, path: path,
                                                      scheme: scheme, headers: headers,
                                                      timeoutSeconds: timeoutSeconds)
        case .tcpSocket(let host, let port):
            command = ProbeRunner.tcpSocketProbeCommand(host: host, port: port,
                                                        timeoutSeconds: timeoutSeconds)
        }
        return await executeExecProbe(command: command, timeoutSeconds: timeoutSeconds)
    }

    // MARK: - exec probe

    private func executeExecProbe(command: [String], timeoutSeconds: Int) async -> Bool {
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
            logger.debug("probe exec: startExec error",
                         metadata: ["pod": .string(podUID), "container": .string(containerName),
                                    "error": .string("\(error)")])
            return false
        }
        guard let session = sessionOrNil else {
            logger.debug("probe exec: no session (shim not found)",
                         metadata: ["pod": .string(podUID), "container": .string(containerName)])
            return false
        }

        // タイムアウト付きで exit code を待つ
        let result = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await event in session.serverEvents {
                    if case .exitCode(let code) = event {
                        return code == 0
                    }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return false
            }
            let r = await group.next() ?? false
            group.cancelAll()
            await session.cancel()
            return r
        }
        return result
    }

    // MARK: - httpGet / tcpSocket probe コマンド生成 (M14: in-VM-netns)

    /// シェル単一引用符内に安全に埋め込めるようエスケープする ('→'\'')。
    static func shSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// httpGet probe を Pod netns 内で実行するシェルコマンドを生成する。
    ///
    /// curl を優先し、無ければ wget にフォールバックする。HTTP ステータス 200-399 を成功とする。
    /// https の場合は kubelet と同様に TLS 検証をスキップする (curl -k / wget --no-check-certificate)。
    static func httpGetProbeCommand(
        host: String, port: Int, path: String, scheme: String,
        headers: [(String, String)], timeoutSeconds: Int
    ) -> [String] {
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        let lscheme = scheme.lowercased()
        let url = "\(lscheme)://\(host):\(port)\(normalizedPath)"
        let qurl = shSingleQuote(url)
        let isTLS = lscheme == "https"

        // curl 経路: ステータスコードを取得して 200-399 を判定する。
        var curlParts = ["curl", "-s", "-o", "/dev/null", "-m", "\(timeoutSeconds)"]
        if isTLS { curlParts.append("-k") }
        for (name, value) in headers {
            curlParts.append("-H")
            curlParts.append(shSingleQuote("\(name): \(value)"))
        }
        curlParts.append(contentsOf: ["-w", "'%{http_code}'", qurl, "2>/dev/null"])
        let curl = "code=$(\(curlParts.joined(separator: " ")))"
        let curlCheck = "\(curl) && [ \"$code\" -ge 200 ] && [ \"$code\" -lt 400 ]"

        // wget フォールバック: busybox wget は 2xx 成功時のみ exit 0。
        var wgetParts = ["wget", "-q", "-O", "/dev/null", "-T", "\(timeoutSeconds)"]
        if isTLS { wgetParts.append("--no-check-certificate") }
        for (name, value) in headers {
            wgetParts.append("--header")
            wgetParts.append(shSingleQuote("\(name): \(value)"))
        }
        wgetParts.append(qurl)
        let wget = wgetParts.joined(separator: " ")

        let script = "if command -v curl >/dev/null 2>&1; then \(curlCheck); else \(wget); fi"
        return ["sh", "-c", script]
    }

    /// tcpSocket probe を Pod netns 内で実行するシェルコマンドを生成する。
    ///
    /// nc -z を優先し、無ければ curl の telnet スキームで接続確立を確認する。
    static func tcpSocketProbeCommand(host: String, port: Int, timeoutSeconds: Int) -> [String] {
        let qhost = shSingleQuote(host)
        let nc = "nc -z -w \(timeoutSeconds) \(qhost) \(port) 2>/dev/null"
        let curl = "curl -s -m \(timeoutSeconds) \(shSingleQuote("telnet://\(host):\(port)")) </dev/null >/dev/null 2>&1"
        let script = "if command -v nc >/dev/null 2>&1; then \(nc); else \(curl); fi"
        return ["sh", "-c", script]
    }
}

// MARK: - PodProbeController

/// Pod ごとの ProbeRunner 群を管理する。PodController が保持する。
actor PodProbeController {
    private var runners: [String: ProbeRunner] = [:]  // podUID → runner

    func startProbes(
        for pod: core.v1.Pod,
        podUID: String,
        podIP: String,
        execRunner: any ExecRunner,
        restarter: (any ContainerRestarter)?,
        readinessCallback: @escaping @Sendable (String, String, Bool) async -> Void,
        logger: Logger
    ) {
        stopProbes(podUID: podUID)

        guard let containers = pod.spec?.containers else { return }

        // 1 Pod に複数コンテナがある場合も、readiness は全コンテナの AND。
        // ここでは コンテナ単位の runner を作り、PodController 側で集約する。
        var hasAnyProbe = false

        for container in containers {
            let containerName = container.name
            // containerPort は Int32 (non-optional) — optional chaining で nil になる場合のみ nil
            let containerPort: Int? = container.ports?.first.map { Int($0.containerPort) }

            var startupDef: (ProbeSpec, ProbeConfig)?
            var livenessDef: (ProbeSpec, ProbeConfig)?
            var readinessDef: (ProbeSpec, ProbeConfig)?

            if let probe = container.startupProbe,
               let spec = ProbeSpec.from(probe, podIP: podIP, containerPort: containerPort) {
                startupDef = (spec, ProbeConfig.from(probe))
                hasAnyProbe = true
            }
            if let probe = container.livenessProbe,
               let spec = ProbeSpec.from(probe, podIP: podIP, containerPort: containerPort) {
                livenessDef = (spec, ProbeConfig.from(probe))
                hasAnyProbe = true
            }
            if let probe = container.readinessProbe,
               let spec = ProbeSpec.from(probe, podIP: podIP, containerPort: containerPort) {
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
            logger.debug("PodProbeController: no probes defined",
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
