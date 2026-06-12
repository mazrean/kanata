// spike-s3-exec-server: K8s 1.36 WebSocket exec パススルー検証 (S3)
// ADR-0007: このスパイクコードは対応 ADR 採択後に削除する
import Darwin
import Foundation
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import HummingbirdWebSocket
import HTTPTypes
import KubeletServer
import Logging
import NIOCore
import NIOFoundationCompat
import NIOSSL
import SpikeSupport
import SwiftkubeClient
import SwiftkubeModel

let logger = SpikeSupport.logger(label: "spike.s3")

// MARK: - Mac IP 取得

func getMacIP() -> String {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0 else { return "127.0.0.1" }
    defer { freeifaddrs(ifaddr) }
    var ptr = ifaddr
    while let current = ptr {
        let name = String(cString: current.pointee.ifa_name)
        guard name == "en0" || name == "en1" else { ptr = current.pointee.ifa_next; continue }
        guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
            ptr = current.pointee.ifa_next; continue
        }
        var sa = addr.pointee
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(&sa, socklen_t(MemoryLayout<sockaddr_in>.size),
                       &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(cString: buf)
        }
        ptr = current.pointee.ifa_next
    }
    return "127.0.0.1"
}

// MARK: - 自己署名証明書生成

func generateSelfSignedCert(ip: String) throws -> (cert: NIOSSLCertificate, key: NIOSSLPrivateKey) {
    let tmpDir = FileManager.default.temporaryDirectory
    let keyPath = tmpDir.appendingPathComponent("s3-spike-key.pem").path
    let certPath = tmpDir.appendingPathComponent("s3-spike-cert.pem").path

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    proc.arguments = [
        "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", certPath,
        "-days", "1", "-nodes",
        "-subj", "/CN=kanata-spike",
        "-addext", "subjectAltName=IP:\(ip),IP:127.0.0.1",
    ]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run(); proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        throw NSError(domain: "spike-s3", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "openssl failed"])
    }
    let cert = try NIOSSLCertificate(file: certPath, format: .pem)
    let key = try NIOSSLPrivateKey(file: keyPath, format: .pem)
    logger.info("self-signed cert generated", metadata: ["ip": .string(ip)])
    return (cert, key)
}

// MARK: - Pipe サブプロセス(non-tty: stdout/stderr 分離、stdin/stdout/stderr を pipe 接続)

final class PipeProcess: @unchecked Sendable {
    let stdinWrite: Int32
    let stdoutRead: Int32
    let stderrRead: Int32
    private let pid: pid_t

    init(command: [String]) throws {
        var stdinPipe: [Int32] = [0, 0]   // [0]=read, [1]=write
        var stdoutPipe: [Int32] = [0, 0]
        var stderrPipe: [Int32] = [0, 0]
        guard Darwin.pipe(&stdinPipe) == 0,
              Darwin.pipe(&stdoutPipe) == 0,
              Darwin.pipe(&stderrPipe) == 0 else {
            throw NSError(domain: "spike-s3", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "pipe() failed"])
        }
        stdinWrite = stdinPipe[1]
        stdoutRead = stdoutPipe[0]
        stderrRead = stderrPipe[0]

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        posix_spawn_file_actions_adddup2(&fileActions, stdinPipe[0],  STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
        // 親側 fd を子プロセスで閉じる
        posix_spawn_file_actions_addclose(&fileActions, stdinPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0])

        let args = command.map { strdup($0) } + [nil]
        var childPid: pid_t = 0
        let ret = posix_spawnp(&childPid, command[0], &fileActions, nil,
                                args, environ)
        args.compactMap { $0 }.forEach { free($0) }
        posix_spawn_file_actions_destroy(&fileActions)
        // 子側 fd は親では不要
        Darwin.close(stdinPipe[0])
        Darwin.close(stdoutPipe[1])
        Darwin.close(stderrPipe[1])

        guard ret == 0 else {
            Darwin.close(stdinPipe[1]); Darwin.close(stdoutPipe[0]); Darwin.close(stderrPipe[0])
            throw NSError(domain: "spike-s3", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "posix_spawnp failed: \(ret)"])
        }
        pid = childPid
    }

    func readStdout() -> Data? {
        var buf = [UInt8](repeating: 0, count: 32768)
        let n = Darwin.read(stdoutRead, &buf, buf.count)
        if n <= 0 { return nil }
        return Data(buf[..<n])
    }

    func readStderr() -> Data? {
        var buf = [UInt8](repeating: 0, count: 32768)
        let n = Darwin.read(stderrRead, &buf, buf.count)
        if n <= 0 { return nil }
        return Data(buf[..<n])
    }

    func writeBytes(_ data: Data) {
        _ = data.withUnsafeBytes { ptr in
            Darwin.write(stdinWrite, ptr.baseAddress!, data.count)
        }
    }

    func closeStdin() { Darwin.close(stdinWrite) }

    func waitExit() -> Int32 {
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return (status >> 8) & 0xff
    }

    func closeFds() {
        Darwin.close(stdoutRead)
        Darwin.close(stderrRead)
    }
}

// MARK: - PTY サブプロセス(posix_spawn + openpty)

final class PTYProcess: @unchecked Sendable {
    let masterFd: Int32
    private let pid: pid_t

    init(command: [String]) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            throw NSError(domain: "spike-s3", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "openpty failed"])
        }
        masterFd = master

        // posix_spawn でサブプロセスを起動し PTY を stdio に接続
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, slave)
        posix_spawn_file_actions_addclose(&fileActions, master)

        var spawnAttrs: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttrs)
        posix_spawnattr_setflags(&spawnAttrs, Int16(POSIX_SPAWN_SETSID))

        let args = command.map { strdup($0) } + [nil]
        var childPid: pid_t = 0
        let ret = posix_spawnp(&childPid, command[0], &fileActions, &spawnAttrs,
                                args, environ)
        args.compactMap { $0 }.forEach { free($0) }
        posix_spawn_file_actions_destroy(&fileActions)
        posix_spawnattr_destroy(&spawnAttrs)
        Darwin.close(slave)

        guard ret == 0 else {
            Darwin.close(master)
            throw NSError(domain: "spike-s3", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "posix_spawnp failed: \(ret)"])
        }
        pid = childPid
    }

    func readBytes() -> Data? {
        var buf = [UInt8](repeating: 0, count: 32768)
        let n = Darwin.read(masterFd, &buf, buf.count)
        if n <= 0 { return nil }
        return Data(buf[..<n])
    }

    func writeBytes(_ data: Data) {
        _ = data.withUnsafeBytes { ptr in
            Darwin.write(masterFd, ptr.baseAddress!, data.count)
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(masterFd, TIOCSWINSZ, &ws)
    }

    func waitExit() -> Int32 {
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return (status >> 8) & 0xff
    }

    func closeFd() { Darwin.close(masterFd) }
}

// MARK: - URLSession TLS バイパス(kind apiserver の自己署名証明書を許容)

final class TLSBypassDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - kubectl patch サブリソース ヘルパー(認証は kubectl context に委譲)
// replace の代わりに merge-patch を使うことで resourceVersion の競合を回避する

func kubectlPatchStatus(resourceType: String, name: String, namespace: String?,
                         patchBody: [String: Any]) async throws {
    let patchData = try JSONSerialization.data(withJSONObject: patchBody)
    let patchStr = String(data: patchData, encoding: .utf8)!
    var args = ["--context", "kind-kanata-dev", "patch", resourceType, name,
                "--subresource=status", "--type=merge",
                "-p", patchStr]
    if let ns = namespace { args += ["-n", ns] }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/local/bin/kubectl")
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    try proc.run(); proc.waitUntilExit()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    guard proc.terminationStatus == 0 else {
        throw NSError(domain: "spike-s3", code: Int(proc.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "kubectl patch \(resourceType)/\(name) --subresource=status failed: \(out)"])
    }
    logger.info("kubectl patch \(resourceType)/\(name) --subresource=status: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
}

// MARK: - fake Node / Pod 登録

func registerResources(kubeClient: KubernetesClient, nodeName: String, macIP: String,
                       namespace: String, podName: String) async throws {
    let now = ISO8601DateFormatter().string(from: Date())

    // Node 作成
    let node = core.v1.Node(
        metadata: meta.v1.ObjectMeta(name: nodeName),
        spec: core.v1.NodeSpec(
            taints: [core.v1.Taint(effect: "NoSchedule", key: "kanata.io/spike", value: "true")]
        )
    )
    _ = try await kubeClient.nodes.create(node)
    logger.info("Node created: \(nodeName)")

    // Node status: declaredFeatures は SwiftkubeModel 未対応のため kubectl patch --subresource=status で送信
    let nodeStatusPatch: [String: Any] = [
        "status": [
            "addresses": [["type": "InternalIP", "address": macIP]],
            "daemonEndpoints": ["kubeletEndpoint": ["Port": 10250]],
            "conditions": [[
                "type": "Ready", "status": "True",
                "reason": "KubeletReady", "message": "kanata-spike is running",
                "lastHeartbeatTime": now, "lastTransitionTime": now,
            ]],
            "declaredFeatures": ["ExtendWebSocketsToKubelet"],
            "nodeInfo": [
                "machineID": "kanata-spike", "systemUUID": "kanata-spike",
                "bootID": "kanata-spike", "kernelVersion": "Darwin",
                "osImage": "macOS", "containerRuntimeVersion": "kanata://spike",
                "kubeletVersion": "v1.36.1", "kubeProxyVersion": "v1.36.1",
                "operatingSystem": "darwin", "architecture": "arm64",
            ] as [String: Any],
        ] as [String: Any],
    ] as [String: Any]
    try await kubectlPatchStatus(resourceType: "node", name: nodeName, namespace: nil,
                                  patchBody: nodeStatusPatch)
    logger.info("Node status: declaredFeatures=[ExtendWebSocketsToKubelet]")

    // Pod 作成
    let pod = core.v1.Pod(
        metadata: meta.v1.ObjectMeta(name: podName, namespace: namespace),
        spec: core.v1.PodSpec(
            containers: [core.v1.Container(image: "alpine:3.20", name: "spike")],
            nodeName: nodeName,
            tolerations: [core.v1.Toleration(effect: "NoSchedule", key: "kanata.io/spike",
                                              operator: "Equal", value: "true")]
        )
    )
    _ = try await kubeClient.namespaceScoped(for: core.v1.Pod.self)
        .create(inNamespace: .namespace(namespace), pod)
    logger.info("Pod created: \(podName)")

    // Pod status を Running に
    let podStatusPatch: [String: Any] = [
        "status": [
            "phase": "Running", "podIP": "10.0.0.1",
            "conditions": [["type": "Ready", "status": "True"]],
            "containerStatuses": [[
                "name": "spike", "ready": true, "restartCount": 0,
                "image": "alpine:3.20", "imageID": "alpine@sha256:placeholder",
                "containerID": "kanata://spike-container",
                "state": ["running": ["startedAt": now]],
            ]],
        ] as [String: Any],
    ] as [String: Any]
    try await kubectlPatchStatus(resourceType: "pod", name: podName, namespace: namespace,
                                  patchBody: podStatusPatch)
    logger.info("Pod status: Running")
}

func cleanupResources(kubeClient: KubernetesClient, nodeName: String,
                      namespace: String, podName: String) async {
    // --force --grace-period=0 で即時削除
    let cleanupProc = Process()
    cleanupProc.executableURL = URL(fileURLWithPath: "/usr/local/bin/kubectl")
    cleanupProc.arguments = [
        "--context", "kind-kanata-dev", "delete", "pod", podName,
        "-n", namespace, "--ignore-not-found",
        "--force", "--grace-period=0",
    ]
    cleanupProc.standardOutput = FileHandle.nullDevice
    cleanupProc.standardError = FileHandle.nullDevice
    try? cleanupProc.run(); cleanupProc.waitUntilExit()

    try? await kubeClient.nodes.delete(name: nodeName)
}

// MARK: - WebSocket exec ハンドラ

struct ExecParams: Sendable {
    let command: [String]
    let tty: Bool
}

// kubectl は query string の値に application/x-www-form-urlencoded の + をスペースとして使う。
// Hummingbird の URI.queryParameters は + をそのまま返すため、手動で + → スペース置換してから
// percent-decode する。
func formDecode(_ s: Substring) -> String {
    let plusReplaced = s.replacingOccurrences(of: "+", with: "%20")
    return plusReplaced.removingPercentEncoding ?? String(s)
}

func parseExecParams(uri: HummingbirdCore.URI) -> ExecParams {
    var commands: [String] = []
    var tty = false
    for (key, value) in uri.queryParameters {
        switch key {
        case "command": commands.append(formDecode(value))
        case "tty": tty = value == "true" || value == "1"
        default: break
        }
    }
    if commands.isEmpty { commands = ["/bin/sh"] }
    return ExecParams(command: commands, tty: tty)
}

// handleExecPTY: tty=true 用。PTY master fd を stdout/stdin 共用。
// プロセス終了(stdout EOF)を検出したら ch3 status を送信して return する。
// inbound(stdin/resize)は別 Task で並行受信し、プロセス終了後にキャンセルする。
func handleExecPTY(params: ExecParams, outbound: WebSocketOutboundWriter,
                   inbound: WebSocketInboundStream, reqLogger: Logger) async throws {
    let proc = try PTYProcess(command: params.command)

    // inbound (stdin / resize) を非同期で受信し続ける Task
    let inboundTask = Task {
        for try await msg in inbound {
            guard msg.opcode == .binary else { continue }
            let data = Data(buffer: msg.data)
            guard let (channel, payload) = WebSocketCodec.decode(frame: data) else { continue }
            switch channel {
            case .stdin:
                proc.writeBytes(payload)
            case .resize:
                if let event = try? JSONDecoder().decode(ResizeEvent.self, from: payload) {
                    proc.resize(cols: event.Width, rows: event.Height)
                    reqLogger.info("resize \(event.Width)x\(event.Height)")
                }
            case .streamClose:
                if payload.first == K8sChannel.stdin.rawValue {
                    let frame = WebSocketCodec.streamCloseFrame(closingChannel: .stdin)
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
                }
            default: break
            }
        }
    }

    // stdout を ch1 として送信。EOF でループが終わる = プロセス終了
    while let data = proc.readBytes() {
        let frame = WebSocketCodec.encode(channel: .stdout, payload: data)
        try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
    }

    inboundTask.cancel()
    let exitCode = proc.waitExit()
    proc.closeFd()

    let statusFrame = try WebSocketCodec.statusFrame(exitCode == 0 ? .success : .nonZeroExit(exitCode))
    try? await outbound.write(.binary(ByteBuffer(bytes: Array(statusFrame))))
    reqLogger.info("exec done (tty)", metadata: ["exitCode": .stringConvertible(exitCode)])
}

// handleExecPipe: tty=false 用。stdout/stderr を別 fd で読んで ch1/ch2 に分離する。
// stdout と stderr 両方が EOF になったらプロセス終了とみなして ch3 を送信する。
func handleExecPipe(params: ExecParams, outbound: WebSocketOutboundWriter,
                    inbound: WebSocketInboundStream, reqLogger: Logger) async throws {
    let proc = try PipeProcess(command: params.command)

    // inbound (stdin / StreamClose) を非同期で受信し続ける Task
    let inboundTask = Task {
        for try await msg in inbound {
            guard msg.opcode == .binary else { continue }
            let data = Data(buffer: msg.data)
            guard let (channel, payload) = WebSocketCodec.decode(frame: data) else { continue }
            switch channel {
            case .stdin:
                proc.writeBytes(payload)
            case .streamClose:
                if payload.first == K8sChannel.stdin.rawValue {
                    proc.closeStdin()
                    let frame = WebSocketCodec.streamCloseFrame(closingChannel: .stdin)
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
                }
            default: break
            }
        }
    }

    // stdout(ch1)と stderr(ch2)を並行して読み、両方 EOF になるまで待つ
    await withTaskGroup(of: Void.self) { group in
        group.addTask {
            while let data = proc.readStdout() {
                let frame = WebSocketCodec.encode(channel: .stdout, payload: data)
                try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
            }
        }
        group.addTask {
            while let data = proc.readStderr() {
                let frame = WebSocketCodec.encode(channel: .stderr, payload: data)
                try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
            }
        }
        await group.waitForAll()
    }

    inboundTask.cancel()
    let exitCode = proc.waitExit()
    proc.closeFds()

    let statusFrame = try WebSocketCodec.statusFrame(exitCode == 0 ? .success : .nonZeroExit(exitCode))
    try? await outbound.write(.binary(ByteBuffer(bytes: Array(statusFrame))))
    reqLogger.info("exec done (pipe)", metadata: ["exitCode": .stringConvertible(exitCode)])
}

func handleExec(params: ExecParams, outbound: WebSocketOutboundWriter,
                inbound: WebSocketInboundStream, reqLogger: Logger) async throws {
    reqLogger.info("exec", metadata: [
        "cmd": .string(params.command.joined(separator: " ")),
        "tty": .stringConvertible(params.tty),
    ])
    if params.tty {
        try await handleExecPTY(params: params, outbound: outbound,
                                inbound: inbound, reqLogger: reqLogger)
    } else {
        try await handleExecPipe(params: params, outbound: outbound,
                                 inbound: inbound, reqLogger: reqLogger)
    }
}

// MARK: - メイン

let macIP = getMacIP()
logger.info("Mac IP: \(macIP)")

let (cert, privKey) = try generateSelfSignedCert(ip: macIP)
let tlsConfig = TLSConfiguration.makeServerConfiguration(
    certificateChain: [.certificate(cert)],
    privateKey: .privateKey(privKey)
)

// kubeClient をグローバルで保持して runService() 完了まで生存させる
nonisolated(unsafe) var kubeClientGlobal: KubernetesClient?

guard let kubeClient = KubernetesClient(
    kubeConfig: try KubeConfig.from(url: URL(fileURLWithPath: "\(NSHomeDirectory())/.kube/config")),
    contextName: "kind-kanata-dev"
) else {
    logger.error("KubernetesClient init failed"); exit(1)
}
kubeClientGlobal = kubeClient

let nodeName = "kanata-spike"
let namespace = "default"
let podName = "kanata-spike-pod"

await cleanupResources(kubeClient: kubeClient, nodeName: nodeName,
                       namespace: namespace, podName: podName)
try await Task.sleep(for: .seconds(2))

do {
    try await registerResources(kubeClient: kubeClient, nodeName: nodeName,
                                macIP: macIP, namespace: namespace, podName: podName)
} catch {
    logger.error("Registration failed: \(error)"); exit(1)
}

logger.info("""
  Node '\(nodeName)' @ \(macIP):10250  declaredFeatures=[ExtendWebSocketsToKubelet]
  Pod  '\(podName)' in '\(namespace)'  status=Running
  Test: kubectl --context kind-kanata-dev exec -it -n \(namespace) \(podName) -c spike -- /bin/sh
  """)

// MARK: - Hummingbird HTTPS + WebSocket

let router = Router(context: BasicWebSocketRequestContext.self)

router.ws("/exec/{namespace}/{pod}/{container}") { request, context -> RouterShouldUpgrade in
    let protocols = request.headers[.secWebSocketProtocol]?
        .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
    if protocols.contains("v5.channel.k8s.io") {
        return .upgrade(HTTPFields([
            HTTPField(name: .secWebSocketProtocol, value: "v5.channel.k8s.io"),
        ]))
    }
    context.logger.warning("rejected: unsupported subprotocol \(protocols)")
    return .dontUpgrade
} onUpgrade: { inbound, outbound, context in
    let params = parseExecParams(uri: context.request.uri)
    context.logger.info("ws exec \(context.request.uri.path)")
    do {
        try await handleExec(params: params, outbound: outbound,
                             inbound: inbound, reqLogger: context.logger)
    } catch {
        context.logger.error("handleExec: \(error)")
    }
}

let serverBuilder = try HTTPServerBuilder.tls(
    .http1WebSocketUpgrade(
        webSocketRouter: router,
        configuration: HTTP1WebSocketUpgradeChannel.Configuration(
            ws: WebSocketServerConfiguration(
                maxFrameSize: 16 * 1024 * 1024,
                autoPing: .disabled
            )
        )
    ),
    tlsConfiguration: tlsConfig
)

let app = Application(
    router: router,
    server: serverBuilder,
    configuration: .init(address: .hostname("0.0.0.0", port: 10250))
)

logger.info("spike-s3 listening 0.0.0.0:10250 (HTTPS+WS)")
try await app.runService()
// アプリ終了後にクライアントをシャットダウン
try? await kubeClientGlobal?.shutdown()
kubeClientGlobal = nil
