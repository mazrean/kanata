// HostPortProxy — extraPortMappings ごとに host ポートを listen し、
//                 Service の NodePort 経由で endpoint pod へ exec-based TCP relay を行う。
//
// 背景:
//   kind の extraPortMappings 相当の機能 (B2a)。
//   macOS host から VM IP への直接 TCP 到達は未確証なため、
//   APIServerProxy と同じく exec-based portforward tunnel を使う。
//   名前解決 (Service ClusterIP ベルト) は行わず、
//   containerPort を「NodePort 番号」と解釈して Service を検索する。
//
// 動作 (per-connection):
//   1. containerPort と一致する nodePort を持つ Service を検索。
//   2. その Service の Ready な endpoint pod アドレスを EndpointSlice から取得。
//   3. endpoint pod IP に対応する pod UID を findPodUID(byPodIP:) で解決。
//   4. その pod UID に対して `kanata-probe portforward --host 127.0.0.1 --port <targetPort>`
//      を exec し、APIServerProxy と同一の relayViaExec で双方向中継する。
//
// 直接到達非依存:
//   host → VM IP の TCP が EHOSTUNREACH でも、exec tunnel は
//   VM 内のプロセスが 127.0.0.1:targetPort に接続するため host 側の IP 到達性に依存しない。

import ClusterManager
import Darwin
import Foundation
import GatewayVM
import KanataCore
import Logging
import SwiftkubeModel

// MARK: - HostPortProxy

/// extraPortMappings 各エントリに対応する exec-based host port proxy。
///
/// `start()` で全 mapping の listen socket を立て、
/// 接続ごとに Service/endpoint 解決 → exec portforward で relay する。
/// `stop()` でソケット + 進行中 relay を全てキャンセルする。
public final class HostPortProxy: Sendable {

    // MARK: - Dependencies

    private let mappings: [ExtraPortMapping]
    private let serviceClient: any K8sServiceClient
    private let endpointSliceClient: any K8sEndpointSliceClient
    private let execRunner: any ExecRunner

    /// endpoint pod IP → pod UID 変換。
    /// PodRuntimeImpl に `findPodUIDByIP(_:) -> String?` を実装して渡す。
    /// (C1 担当の結線時に提供; HostPortProxy はクロージャ経由で受け取る)
    private let findPodUID: @Sendable (String) async -> String?

    /// endpoint pod IP → exec に使う最初のアプリコンテナ名の変換。
    /// PodRuntimeImpl.findPodContainerNameByIP で解決する。nil なら最初のコンテナ名不明。
    /// (C1 担当の結線時に提供; containerName="app" ハードコードを動的化する)
    private let findContainerName: @Sendable (String) async -> String?

    private let logger: Logger

    // MARK: - Cancellation

    private let cancelToken: CancelToken

    /// Sendable な参照型キャンセルフラグ。
    private final class CancelToken: @unchecked Sendable {
        var isCancelled: Bool = false
        let lock = NSLock()

        func cancel() { lock.withLock { isCancelled = true } }
        var value: Bool { lock.withLock { isCancelled } }
    }

    // MARK: - Relay ターゲットキュー (APIServerProxy と同一パターン)

    /// 全 relay I/O を高 QoS の専用レーンで走らせるためのプロセス共有ターゲットキュー。
    private static let relayTargetQueue = DispatchQueue(
        label: "io.kanata.hostport.relay.pool",
        qos: .userInitiated,
        attributes: .concurrent
    )

    // MARK: - init

    /// - Parameters:
    ///   - mappings: NodeDescriptor.extraPortMappings。TCP のみ処理し、他は skip する。
    ///   - serviceClient: Service 一覧を取得する K8s API クライアント。
    ///   - endpointSliceClient: EndpointSlice 一覧を取得する K8s API クライアント。
    ///   - execRunner: pod への exec tunnel を開始する ExecRunner。
    ///   - findPodUID: pod IP → pod UID 変換クロージャ。PodRuntimeImpl.findPodUIDByIP から DI する。
    ///   - findContainerName: pod IP → 最初のアプリコンテナ名変換クロージャ。
    ///                        PodRuntimeImpl.findPodContainerNameByIP から DI する。
    ///                        nil を返した場合は exec をスキップして接続を閉じる。
    ///   - logger: ロガー。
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

    /// 各 mapping のリスナーを起動する非同期ループ。
    /// Task キャンセルまたは `stop()` 呼び出しで終了する。
    public func start() async {
        // TCP 以外は skip(UDP/SCTP は exec-based tunnel で非対応)
        let tcpMappings = mappings.filter {
            $0.`protocol`.uppercased() == "TCP"
        }
        guard !tcpMappings.isEmpty else {
            logger.info("HostPortProxy: TCP extraPortMappings なし — 起動をスキップ")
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

    /// 全リスナーと進行中 relay を停止する (graceful)。
    public func stop() {
        cancelToken.cancel()
        logger.info("HostPortProxy: stop() 呼び出し — 全リスナーをキャンセル")
    }

    // MARK: - Per-mapping listener

    /// 1 mapping 分の listen + accept ループ。
    /// withTaskGroup で spawned connection タスクをグループ管理し、
    /// stop()/Task キャンセル検知時に cancelAll() で全 relay を畳む。
    private func runListener(mapping: ExtraPortMapping) async {
        let listenAddr = mapping.listenAddress.isEmpty ? "127.0.0.1" : mapping.listenAddress
        let hostPort = Int32(mapping.hostPort)
        let nodePort = mapping.containerPort  // containerPort = NodePort 番号と解釈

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

        // withTaskGroup で accept と各 connection タスクをまとめて管理する。
        // stop() → cancelToken.value == true を accept ループが検知すると
        // group.cancelAll() を呼び、グループ内の全 relay タスクを協調キャンセルする。
        await withTaskGroup(of: Void.self) { group in
            while !Task.isCancelled && !cancelToken.value {
                let clientFD = Darwin.accept(serverFD, nil, nil)
                if clientFD < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        try? await Task.sleep(for: .milliseconds(20))
                        // スリープ後にキャンセル状態を再チェックする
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
                // Task.detached ではなく group.addTask で管理下に置く。
                // accept ループが break した後も group.waitForAll() で
                // 全 relay 完了を待ち、キャンセル時は cancelAll() で畳む。
                group.addTask {
                    // Task キャンセルまたは cancelToken を早期チェック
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

            // accept ループを抜けた(stop() または Task キャンセル)ので
            // 進行中の全 connection タスクをキャンセルして畳む。
            group.cancelAll()
        }
    }

    // MARK: - Socket 生成

    /// `address:port` で listen するソケットを作成し、fd を返す。
    /// 失敗時は nil を返す(致命エラーにしない)。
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
                "HostPortProxy: bind \(address):\(port) failed — proxy 無しで継続",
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

    /// clientFD に対して Service/endpoint 解決 → exec portforward → 双方向 relay を行う。
    /// Task キャンセル検知時は早期 return し、fd close は relayViaExec 内の
    /// DispatchSource cancel handler に委ねる(直接 open の場合は defer で close)。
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
        // relayViaExec に到達する前にキャンセルされた場合はここで close して返す。
        // relayViaExec に入った場合は DispatchSource cancel handler が close を担う。
        var reachedRelay = false
        defer {
            if !reachedRelay {
                Darwin.close(clientFD)
            }
        }

        // Task キャンセル早期チェック
        guard !Task.isCancelled else { return }

        let flags = Darwin.fcntl(clientFD, F_GETFL)
        _ = Darwin.fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

        // Service / endpoint 解決
        guard let (podUID, podIP, targetPort) = await resolveEndpoint(
            nodePort: nodePort,
            serviceClient: serviceClient,
            endpointSliceClient: endpointSliceClient,
            findPodUID: findPodUID,
            logger: logger
        ) else {
            logger.warning(
                "HostPortProxy: endpoint 解決失敗 — 接続を閉じます",
                metadata: ["nodePort": .string("\(nodePort)")]
            )
            return
        }

        // pod IP からコンテナ名を動的解決する。
        // kanata-probe portforward は任意コンテナの VM 内 loopback に転送するため、
        // 最初のアプリコンテナ名を使う (pod は通常 1 コンテナ構成が多い)。
        guard let containerName = await findContainerName(podIP) else {
            logger.warning(
                "HostPortProxy: コンテナ名を解決できず — 接続を閉じます",
                metadata: ["podUID": .string(podUID), "nodePort": .string("\(nodePort)")]
            )
            return
        }

        // exec portforward tunnel 確立 + relay
        // `kanata-probe portforward` は 127.0.0.1:targetPort へ接続する
        // (VM 内 loopback を使うため host→VM の直接 IP 到達性に依存しない)
        let session: any ExecSession
        do {
            guard let s = try await execRunner.startExec(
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
            ) else {
                logger.warning(
                    "HostPortProxy: startExec returned nil",
                    metadata: ["podUID": .string(podUID), "nodePort": .string("\(nodePort)")]
                )
                return
            }
            session = s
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

        // relay に入る前にキャンセル状態を再チェック
        guard !Task.isCancelled else { return }

        // relayViaExec に fd の close を委ねる(DispatchSource cancel handler 内で実施)。
        // ここ以降は defer の Darwin.close(clientFD) を無効化する。
        reachedRelay = true
        let connected = await relayViaExec(clientFD: clientFD, session: session)
        if !connected {
            logger.debug(
                "HostPortProxy: portforward tunnel に upstream から応答なし",
                metadata: ["podUID": .string(podUID), "nodePort": .string("\(nodePort)")]
            )
        }
    }

    // MARK: - Service / endpoint 解決

    /// nodePort と一致する Service を見つけ、Ready endpoint の pod UID / pod IP / targetPort を返す。
    ///
    /// - 取得する API は list(オンデマンド)。レイテンシは接続ごとに発生するが、
    ///   常駐 informer との依存結合を避けてシンプルさを優先する。
    /// - nodePort を持つ Service が見つからない / endpoint が 0 件の場合は nil を返す。
    private static func resolveEndpoint(
        nodePort: Int,
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        findPodUID: @Sendable (String) async -> String?,
        logger: Logger
    ) async -> (podUID: String, podIP: String, targetPort: Int32)? {

        // Service 一覧を取得
        let services: [core.v1.Service]
        do {
            (services, _) = try await serviceClient.listServices()
        } catch {
            logger.warning(
                "HostPortProxy: Service list 取得失敗",
                metadata: ["error": .string("\(error)")]
            )
            return nil
        }

        // nodePort が一致する Service を検索
        // Service.spec.ports[].nodePort と照合する
        guard let (targetSvc, targetPort) = findServiceByNodePort(
            services: services,
            nodePort: nodePort,
            logger: logger
        ) else {
            logger.debug(
                "HostPortProxy: nodePort に一致する Service が見つからない",
                metadata: ["nodePort": .string("\(nodePort)")]
            )
            return nil
        }

        guard
            let ns = targetSvc.metadata?.namespace,
            let name = targetSvc.metadata?.name
        else { return nil }

        // EndpointSlice 一覧を取得
        let slices: [RawEndpointSlice]
        do {
            (slices, _) = try await endpointSliceClient.listEndpointSlices()
        } catch {
            logger.warning(
                "HostPortProxy: EndpointSlice list 取得失敗",
                metadata: ["error": .string("\(error)")]
            )
            return nil
        }

        // Service に対応する EndpointSlice を絞り込む
        let svcKey = "\(ns)/\(name)"
        let svcSlices = slices.filter { slice in
            guard
                let sliceNS = slice.metadata.namespace,
                let svcName = slice.metadata.labels?["kubernetes.io/service-name"]
            else { return false }
            return "\(sliceNS)/\(svcName)" == svcKey
        }

        // Ready な IPv4 endpoint アドレスを収集
        let readyAddresses: [String] = svcSlices.flatMap { slice -> [String] in
            guard slice.addressType == "IPv4" else { return [] }
            return slice.endpoints.flatMap { ep -> [String] in
                // conditions.ready が nil の場合は true と解釈 (K8s 仕様)
                guard ep.conditions?.ready != false else { return [] }
                return ep.addresses
            }
        }

        guard !readyAddresses.isEmpty else {
            logger.debug(
                "HostPortProxy: Ready endpoint が見つからない",
                metadata: ["service": .string(svcKey), "nodePort": .string("\(nodePort)")]
            )
            return nil
        }

        // Ready endpoint の中から pod UID を解決できる最初の1件を使う
        for podIP in readyAddresses {
            if let uid = await findPodUID(podIP) {
                logger.debug(
                    "HostPortProxy: endpoint 解決",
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
            "HostPortProxy: Ready endpoint はあるが pod UID 変換できず",
            metadata: [
                "service": .string(svcKey),
                "addresses": .string(readyAddresses.joined(separator: ",")),
            ]
        )
        return nil
    }

    /// Service 一覧から nodePort に一致するものを見つけ、(Service, targetPort) を返す。
    private static func findServiceByNodePort(
        services: [core.v1.Service],
        nodePort: Int,
        logger: Logger
    ) -> (core.v1.Service, Int32)? {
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

                // targetPort を解決する:
                //   - IntOrString は Codable struct。ProxyReconciler と同じく JSON 経由で数値を取り出す。
                //   - 名前付き targetPort の場合は JSON デコードが失敗するため svcPort.port にフォールバック。
                let resolvedTarget: Int32
                if let tv = svcPort.targetPort,
                   let data = try? JSONEncoder().encode(tv),
                   let intVal = try? JSONDecoder().decode(Int32.self, from: data) {
                    resolvedTarget = intVal
                } else {
                    // 名前付き targetPort または targetPort 未指定: svcPort.port にフォールバック
                    resolvedTarget = svcPort.port
                    if svcPort.targetPort != nil {
                        logger.debug(
                            "HostPortProxy: 名前付き targetPort — svcPort にフォールバック",
                            metadata: ["svcPort": .string("\(svcPort.port)")]
                        )
                    }
                }

                return (svc, resolvedTarget)
            }
        }
        return nil
    }

    // MARK: - relayViaExec (APIServerProxy と同一パターン)

    /// clientFD ↔ exec session の双方向中継。
    /// exec stdout に 1 バイト以上受信した (upstream に接続できた) 場合は true を返す。
    ///
    /// fd close の責任:
    ///   この関数は clientFD の close を「必ず」担う。
    ///   handleConnection の defer { Darwin.close(clientFD) } は
    ///   relayViaExec 呼び出し前に reachedRelay = true で無効化されているため、
    ///   ここでの close が唯一の close となる。
    ///
    ///   DispatchSource のキャンセルと fd close の順序:
    ///     relayTargetQueue は concurrent キューなため event handler と cancel handler の
    ///     実行順は保証されない。これを解決するため、各 source に専用のシリアルキューを作成し、
    ///     それを DispatchSource のターゲットキューとして使う。
    ///     シリアルキュー上では event handler と cancel handler は逐次実行されるため、
    ///     cancel handler 実行時点で event handler(Darwin.read) は完了済みが保証される。
    ///     cancel handler で cont.finish() → Darwin.close(clientFD) の順で実施することで
    ///     close 済み fd への read が起きない。
    private static func relayViaExec(
        clientFD: Int32,
        session: any ExecSession
    ) async -> Bool {
        let (clientStream, cont) = AsyncStream<Data>.makeStream()

        // 接続ごとに専用シリアルキューを作成する。
        // event handler と cancel handler が同一シリアルキュー上で逐次実行されることを保証し、
        // cancel handler 実行時に event handler の Darwin.read が完了済みであることを確実にする。
        // relayTargetQueue を targetQueue に指定することで QoS は共有プールに引き継がれる。
        let srcQueue = DispatchQueue(
            label: "io.kanata.hostport.relay.conn",
            target: relayTargetQueue
        )

        // clientFD → AsyncStream ブリッジ (DispatchSource ベース・ノンブロッキング)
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
        // cancel handler: srcQueue(シリアル)上で event handler の後に実行されることが保証される。
        // そのため cont.finish() → Darwin.close(clientFD) の順で close 済み fd への read は起きない。
        src.setCancelHandler {
            cont.finish()
            Darwin.close(clientFD)
        }
        src.activate()

        // 全終了パス(正常終了・片側EOF・Task キャンセル・exec 失敗後)で
        // 必ず DispatchSource を閉じるための同期 cleanup。
        //   src.cancel() → cancel handler が cont.finish() → Darwin.close(clientFD) を実行。
        //   cont.finish() は stdin タスク側 clientStream の終端も保証する(冪等)。
        func teardownSource() {
            cont.finish()
            src.cancel()
        }

        // 全終了パスで必ず exec session を閉じるための非同期 cleanup。
        // session.cancel() は async のため defer(同期)からは呼べない。
        // また stop() でこの Task 自身がキャンセルされている場合、
        // キャンセル済み Task 内の `await session.cancel()` は中断され得るため、
        // キャンセルから切り離した Task.detached 上で確実に完遂させる。
        func teardownSession() async {
            let s = session
            await Task.detached { await s.cancel() }.value
        }

        // withTaskGroup(of: Bool.self):
        //   - exec stdout タスクが "upstream から受信した" (Bool) を返す。
        //   - 先に完了した側の結果を取り、他方をキャンセルして終了。
        // withTaskGroup は structured concurrency により全子タスクの完了を待ってから戻る。
        // したがって正常終了でも、stop()→cancelAll() による Task キャンセルでも、
        // ここを抜けた時点で双方向 relay ループは確実に終了している。
        let gotData = await withTaskGroup(of: Bool.self) { group in
            // client → exec stdin (受信判定に無関係 → 常に false を返す)
            group.addTask {
                for await data in clientStream {
                    await session.send(.stdin(data))
                }
                await session.send(.stdinClose)
                return false
            }

            // exec stdout → client (upstream から 1 バイトでも届いたら true を返す)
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

            // どちらか一方が終了したら他方もキャンセルして中継を閉じる。
            // group.next() は Task キャンセル時に nil を返し得る(子が cancel で早期終了)。
            let result = (await group.next()) ?? false
            group.cancelAll()
            return result
        }

        // 正常終了・片側EOF・キャンセル・exec 失敗後 — 全パスがここを必ず通る。
        // (withTaskGroup は子完了を待って戻るため、Task キャンセル時もここに到達する)
        teardownSource()
        await teardownSession()

        return gotData
    }
}
