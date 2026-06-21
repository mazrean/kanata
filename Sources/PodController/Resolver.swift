// Resolver — ConfigMap/Secret/env/downwardAPI/volume の解決とホスト実体化
//
// 責務:
//   - ConfigMap / Secret を SwiftkubeClient で fetch
//   - env(plain value / valueFrom / envFrom)を解決して [String: String] に展開
//   - downwardAPI (fieldRef / resourceFieldRef) を env / volume 形式で解決
//   - emptyDir / configMap / secret / downwardAPI / projected volume を
//     <run-dir>/pods/<uid>/volumes/<name>/ に実体化
//   - projected volume (serviceAccountToken は TokenRequest から受け取る) を合成
//   - 欠落 ConfigMap/Secret は FailedMount Event + Pending 維持のため ResolveError を throw
//
// 設計原則 (ADR-0004):
//   API 解決と実体化は全部 kanata 側。shim は資格情報を持たない。
//   Secret をディスクに書く件はセキュリティ注記: 将来 tmpfs 化予定。

import Foundation
import Logging
import PodRuntime
import SwiftkubeClient
import SwiftkubeModel

// MARK: - K8sConfigMapClient

public protocol K8sConfigMapClient: Sendable {
    func getConfigMap(namespace: String, name: String) async throws -> core.v1.ConfigMap
}

extension KubernetesClient: K8sConfigMapClient {
    public func getConfigMap(namespace: String, name: String) async throws -> core.v1.ConfigMap {
        try await namespaceScoped(for: core.v1.ConfigMap.self).get(in: .namespace(namespace), name: name)
    }
}

// MARK: - K8sSecretClient

public protocol K8sSecretClient: Sendable {
    func getSecret(namespace: String, name: String) async throws -> core.v1.Secret
}

extension KubernetesClient: K8sSecretClient {
    public func getSecret(namespace: String, name: String) async throws -> core.v1.Secret {
        try await namespaceScoped(for: core.v1.Secret.self).get(in: .namespace(namespace), name: name)
    }
}

// MARK: - ResolveError

public enum ResolveError: Error, CustomStringConvertible {
    case configMapNotFound(namespace: String, name: String)
    case secretNotFound(namespace: String, name: String)
    case configMapKeyNotFound(configMapName: String, key: String)
    case secretKeyNotFound(secretName: String, key: String)
    case fieldRefUnsupported(fieldPath: String)
    case resourceFieldRefUnsupported(resource: String)

    public var description: String {
        switch self {
        case .configMapNotFound(let ns, let name):
            return "ConfigMap \(ns)/\(name) not found"
        case .secretNotFound(let ns, let name):
            return "Secret \(ns)/\(name) not found"
        case .configMapKeyNotFound(let cm, let key):
            return "ConfigMap \(cm) missing key '\(key)'"
        case .secretKeyNotFound(let secret, let key):
            return "Secret \(secret) missing key '\(key)'"
        case .fieldRefUnsupported(let path):
            return "downwardAPI fieldPath '\(path)' is not supported"
        case .resourceFieldRefUnsupported(let resource):
            return "downwardAPI resourceFieldRef '\(resource)' is not supported"
        }
    }
}

// MARK: - ResolvedVolumeSource

/// Resolver が volume ごとに生成するホスト側ディレクトリ情報。
/// PodSpec.volumes の hostPath として使われる。
struct ResolvedVolumeSource {
    let name: String
    let hostPath: String
    let readOnly: Bool
}

// MARK: - Resolver

/// SwiftkubeModel の Pod から PodSpec(解決済み型)を生成するコンポーネント。
///
/// 使い方:
/// ```swift
/// let spec = try await Resolver(
///     configMapClient: k8sClient,
///     secretClient: k8sClient,
///     runDir: "/home/user/.kanata/run",
///     nodeName: "mynode",
///     logger: logger
/// ).resolve(pod: pod, podIP: "192.168.210.2")
/// ```
public struct Resolver: Sendable {
    private let configMapClient: any K8sConfigMapClient
    private let secretClient: any K8sSecretClient
    private let runDir: String
    private let nodeName: String
    private let logger: Logger
    /// kubernetes master Service の ClusterIP (KUBERNETES_SERVICE_HOST 注入に使う)。
    /// デフォルトは serviceCIDR "10.96.0.0/12" の第一ホストアドレス。
    private let kubernetesServiceHost: String
    /// kubernetes master Service のポート (KUBERNETES_SERVICE_PORT 注入に使う)。
    private let kubernetesServicePort: String

    public init(
        configMapClient: any K8sConfigMapClient,
        secretClient: any K8sSecretClient,
        runDir: String,
        nodeName: String,
        logger: Logger,
        kubernetesServiceHost: String = "10.96.0.1",
        kubernetesServicePort: String = "443"
    ) {
        self.configMapClient = configMapClient
        self.secretClient = secretClient
        self.runDir = runDir
        self.nodeName = nodeName
        self.logger = logger
        self.kubernetesServiceHost = kubernetesServiceHost
        self.kubernetesServicePort = kubernetesServicePort
    }

    // MARK: - Public API

    /// Pod をフルに解決して PodSpec を返す。
    ///
    /// - Parameters:
    ///   - pod: kube-apiserver から取得した Pod オブジェクト
    ///   - podIP: IP 割当済みの Pod IP (downwardAPI status.podIP 解決に必要)
    ///   - saTokens: ServiceAccount トークン (projected volume 合成用; namespace → token)
    /// - Throws: `ResolveError` (欠落 ConfigMap/Secret 等)
    public func resolve(
        pod: core.v1.Pod,
        podIP: String,
        saTokens: [String: String] = [:]
    ) async throws -> PodSpec {
        let uid = pod.metadata?.uid ?? ""
        let namespace = pod.metadata?.namespace ?? "default"
        let name = pod.metadata?.name ?? ""

        let podVolumesDir = "\(runDir)/pods/\(uid)/volumes"
        try FileManager.default.createDirectory(
            atPath: podVolumesDir,
            withIntermediateDirectories: true
        )

        // --- キャッシュ: 同じ ConfigMap / Secret を複数 volume/env から参照するケース ---
        var configMapCache: [String: core.v1.ConfigMap] = [:]
        var secretCache: [String: core.v1.Secret] = [:]

        // フェッチヘルパー
        func fetchConfigMap(_ cmName: String) async throws -> core.v1.ConfigMap {
            if let cached = configMapCache[cmName] { return cached }
            do {
                let cm = try await configMapClient.getConfigMap(namespace: namespace, name: cmName)
                configMapCache[cmName] = cm
                return cm
            } catch let error as SwiftkubeClientError {
                if case .statusError(let status) = error, status.code == 404 {
                    throw ResolveError.configMapNotFound(namespace: namespace, name: cmName)
                }
                throw error
            }
        }

        func fetchSecret(_ secretName: String) async throws -> core.v1.Secret {
            if let cached = secretCache[secretName] { return cached }
            do {
                let secret = try await secretClient.getSecret(namespace: namespace, name: secretName)
                secretCache[secretName] = secret
                return secret
            } catch let error as SwiftkubeClientError {
                if case .statusError(let status) = error, status.code == 404 {
                    throw ResolveError.secretNotFound(namespace: namespace, name: secretName)
                }
                throw error
            }
        }

        // downwardAPI fieldRef 解決ヘルパー
        func resolveFieldRef(_ fieldPath: String) throws -> String {
            switch fieldPath {
            case "metadata.name":        return name
            case "metadata.namespace":   return namespace
            case "metadata.uid":         return uid
            case "status.podIP":         return podIP
            case "spec.nodeName":        return nodeName
            case "spec.serviceAccountName":
                return pod.spec?.serviceAccountName ?? "default"
            case "metadata.labels":
                let labels = pod.metadata?.labels ?? [:]
                return labels.sorted(by: { $0.key < $1.key })
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: "\n")
            case "metadata.annotations":
                let annotations = pod.metadata?.annotations ?? [:]
                return annotations.sorted(by: { $0.key < $1.key })
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: "\n")
            default:
                throw ResolveError.fieldRefUnsupported(fieldPath: fieldPath)
            }
        }

        // resourceFieldRef 解決ヘルパー
        func resolveResourceFieldRef(_ resource: String, container: core.v1.Container) throws -> String {
            switch resource {
            case "limits.cpu":
                return container.resources?.limits?["cpu"]?.description ?? "0"
            case "limits.memory":
                return container.resources?.limits?["memory"]?.description ?? "0"
            case "requests.cpu":
                return container.resources?.requests?["cpu"]?.description ?? "0"
            case "requests.memory":
                return container.resources?.requests?["memory"]?.description ?? "0"
            default:
                throw ResolveError.resourceFieldRefUnsupported(resource: resource)
            }
        }

        // 1 コンテナ分の env を解決する
        func resolveEnv(
            container: core.v1.Container
        ) async throws -> [String: String] {
            var result: [String: String] = [:]

            // kubelet が全 Pod へ注入する kubernetes master Service の環境変数。
            // in-cluster client (client-go 等) が KUBERNETES_SERVICE_HOST/PORT に依存するため必須。
            // ユーザ定義の envFrom/env を後から適用することで Pod 定義側が上書きできる(後勝ち)。
            let kHost = kubernetesServiceHost
            let kPort = kubernetesServicePort
            result["KUBERNETES_SERVICE_HOST"]                         = kHost
            result["KUBERNETES_SERVICE_PORT"]                         = kPort
            result["KUBERNETES_SERVICE_PORT_HTTPS"]                   = kPort
            result["KUBERNETES_PORT"]                                 = "tcp://\(kHost):\(kPort)"
            result["KUBERNETES_PORT_\(kPort)_TCP"]                   = "tcp://\(kHost):\(kPort)"
            result["KUBERNETES_PORT_\(kPort)_TCP_PROTO"]             = "tcp"
            result["KUBERNETES_PORT_\(kPort)_TCP_PORT"]              = kPort
            result["KUBERNETES_PORT_\(kPort)_TCP_ADDR"]              = kHost

            // envFrom (configMapRef / secretRef バルク) — spec 上は containers[].envFrom
            for envFrom in container.envFrom ?? [] {
                let prefix = envFrom.prefix ?? ""
                if let cmRef = envFrom.configMapRef {
                    let cmName = cmRef.name ?? ""
                    // optional: true のとき欠落を無視
                    do {
                        let cm = try await fetchConfigMap(cmName)
                        for (k, v) in cm.data ?? [:] {
                            result["\(prefix)\(k)"] = v
                        }
                    } catch ResolveError.configMapNotFound where cmRef.optional == true {
                        logger.debug("Resolver: optional ConfigMap not found, skipping",
                                     metadata: ["name": .string(cmName)])
                    }
                }
                if let secretRef = envFrom.secretRef {
                    let secretName = secretRef.name ?? ""
                    do {
                        let secret = try await fetchSecret(secretName)
                        // Secret.data は base64 エンコード済み文字列 (SwiftkubeModel は wire フォーマットをそのまま保持)
                        // env 用に base64 デコードして UTF-8 文字列に変換する
                        for (k, v) in secret.data ?? [:] {
                            result["\(prefix)\(k)"] = decodeSecretValue(v)
                        }
                        // stringData は平文
                        for (k, v) in secret.stringData ?? [:] {
                            result["\(prefix)\(k)"] = v
                        }
                    } catch ResolveError.secretNotFound where secretRef.optional == true {
                        logger.debug("Resolver: optional Secret not found, skipping",
                                     metadata: ["name": .string(secretName)])
                    }
                }
            }

            // env (plain value / valueFrom)
            for envVar in container.env ?? [] {
                if let plainValue = envVar.value {
                    // plain value ($(VAR) 展開は M3 範囲外)
                    result[envVar.name] = plainValue
                } else if let valueFrom = envVar.valueFrom {
                    if let cmKeyRef = valueFrom.configMapKeyRef {
                        let cmName = cmKeyRef.name ?? ""
                        let key = cmKeyRef.key
                        do {
                            let cm = try await fetchConfigMap(cmName)
                            guard let v = cm.data?[key] else {
                                if cmKeyRef.optional == true {
                                    logger.debug("Resolver: optional configMapKeyRef missing key, skipping",
                                                 metadata: ["cm": .string(cmName), "key": .string(key)])
                                    continue
                                }
                                throw ResolveError.configMapKeyNotFound(configMapName: cmName, key: key)
                            }
                            result[envVar.name] = v
                        } catch ResolveError.configMapNotFound where cmKeyRef.optional == true {
                            logger.debug("Resolver: optional ConfigMap not found, skipping",
                                         metadata: ["name": .string(cmName)])
                        }
                    } else if let secretKeyRef = valueFrom.secretKeyRef {
                        let secretName = secretKeyRef.name ?? ""
                        let key = secretKeyRef.key
                        do {
                            let secret = try await fetchSecret(secretName)
                            // Secret.data は base64 エンコード済み文字列。stringData は平文。
                            // stringData を優先してマージし、base64 デコードして env に渡す
                            let rawValue: String?
                            if let sv = secret.stringData?[key] {
                                rawValue = sv  // 平文
                            } else if let b64 = secret.data?[key] {
                                rawValue = decodeSecretValue(b64)  // base64 デコード
                            } else {
                                rawValue = nil
                            }
                            guard let value = rawValue else {
                                if secretKeyRef.optional == true {
                                    logger.debug("Resolver: optional secretKeyRef missing key, skipping",
                                                 metadata: ["secret": .string(secretName), "key": .string(key)])
                                    continue
                                }
                                throw ResolveError.secretKeyNotFound(secretName: secretName, key: key)
                            }
                            result[envVar.name] = value
                        } catch ResolveError.secretNotFound where secretKeyRef.optional == true {
                            logger.debug("Resolver: optional Secret not found, skipping",
                                         metadata: ["name": .string(secretName)])
                        }
                    } else if let fieldRef = valueFrom.fieldRef {
                        result[envVar.name] = try resolveFieldRef(fieldRef.fieldPath)
                    } else if let resourceFieldRef = valueFrom.resourceFieldRef {
                        result[envVar.name] = try resolveResourceFieldRef(
                            resourceFieldRef.resource,
                            container: container
                        )
                    }
                }
            }

            return result
        }

        // --- Volume 実体化 ---
        var resolvedVolumes: [String: ResolvedVolumeSource] = [:]

        for vol in pod.spec?.volumes ?? [] {
            let volDir = "\(podVolumesDir)/\(vol.name)"
            try FileManager.default.createDirectory(atPath: volDir, withIntermediateDirectories: true)

            if vol.emptyDir != nil {
                // emptyDir: rw の空ディレクトリをそのまま使う
                resolvedVolumes[vol.name] = ResolvedVolumeSource(
                    name: vol.name,
                    hostPath: volDir,
                    readOnly: false
                )

            } else if let cmVol = vol.configMap {
                let cmName = cmVol.name ?? ""
                do {
                    let cm = try await fetchConfigMap(cmName)
                    try materializeConfigMap(cm, to: volDir, items: cmVol.items)
                } catch ResolveError.configMapNotFound where cmVol.optional == true {
                    logger.debug("Resolver: optional ConfigMap volume not found, using empty dir",
                                 metadata: ["name": .string(cmName)])
                }
                resolvedVolumes[vol.name] = ResolvedVolumeSource(
                    name: vol.name,
                    hostPath: volDir,
                    readOnly: true
                )

            } else if let secretVol = vol.secret {
                let secretName = secretVol.secretName ?? ""
                do {
                    let secret = try await fetchSecret(secretName)
                    try materializeSecret(secret, to: volDir, items: secretVol.items)
                } catch ResolveError.secretNotFound where secretVol.optional == true {
                    logger.debug("Resolver: optional Secret volume not found, using empty dir",
                                 metadata: ["name": .string(secretName)])
                }
                resolvedVolumes[vol.name] = ResolvedVolumeSource(
                    name: vol.name,
                    hostPath: volDir,
                    readOnly: true
                )

            } else if let daVol = vol.downwardAPI {
                try materializeDownwardAPI(
                    daVol,
                    to: volDir,
                    pod: pod,
                    podIP: podIP,
                    nodeName: nodeName,
                    resolveFieldRef: resolveFieldRef
                )
                resolvedVolumes[vol.name] = ResolvedVolumeSource(
                    name: vol.name,
                    hostPath: volDir,
                    readOnly: true
                )

            } else if let projVol = vol.projected {
                try await materializeProjected(
                    projVol,
                    to: volDir,
                    pod: pod,
                    podIP: podIP,
                    saTokens: saTokens,
                    fetchConfigMap: fetchConfigMap,
                    fetchSecret: fetchSecret,
                    resolveFieldRef: resolveFieldRef
                )
                resolvedVolumes[vol.name] = ResolvedVolumeSource(
                    name: vol.name,
                    hostPath: volDir,
                    readOnly: true
                )

            } else if let hpVol = vol.hostPath {
                // hostPath は通常 Pod では validatePodSpec が弾くが、
                // static pod (kanata.io/static-pod=true) は PKI マウント等のために許可している。
                // ホスト側パスをそのまま virtiofs マウントに pass-through する。
                let isStaticPod = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"
                if isStaticPod {
                    let hp = hpVol.path
                    resolvedVolumes[vol.name] = ResolvedVolumeSource(
                        name: vol.name,
                        hostPath: hp,
                        readOnly: false
                    )
                    logger.debug("Resolver: hostPath pass-through for static pod",
                                 metadata: ["volume": .string(vol.name), "path": .string(hp)])
                }
                // 通常 Pod の場合は resolvedVolumes に追加しない(validationが弾いているため到達しないはずだが念のため)
            }
        }

        // --- volumes → VolumeSpec 変換 (Pod レベル) ---
        // コンテナが volumeMounts で参照している volume だけを Pod の virtiofs マウントに含める
        var mountedVolumeNames: Set<String> = []
        for c in (pod.spec?.containers ?? []) + (pod.spec?.initContainers ?? []) {
            for vm in c.volumeMounts ?? [] {
                mountedVolumeNames.insert(vm.name)
            }
        }

        var podVolumeSpecs: [VolumeSpec] = []
        for (volName, resolved) in resolvedVolumes where mountedVolumeNames.contains(volName) {
            podVolumeSpecs.append(VolumeSpec(
                name: volName,
                hostPath: resolved.hostPath,
                readOnly: resolved.readOnly
            ))
        }

        // --- コンテナスペック組み立てヘルパー ---
        func buildContainerSpec(_ container: core.v1.Container) async throws -> ContainerSpec {
            let env = try await resolveEnv(container: container)

            // コンテナ別 volumeMounts を ContainerVolumeMount に変換
            let cVolumeMounts: [ContainerVolumeMount] = (container.volumeMounts ?? []).compactMap { vm in
                guard resolvedVolumes[vm.name] != nil else { return nil }
                return ContainerVolumeMount(
                    volumeName: vm.name,
                    mountPath: vm.mountPath,
                    readOnly: vm.readOnly ?? false
                )
            }

            return ContainerSpec(
                name: container.name,
                image: container.image ?? "",
                command: container.command ?? [],
                args: container.args ?? [],
                env: env,
                volumeMounts: cVolumeMounts
            )
        }

        // init コンテナ
        var initContainerSpecs: [ContainerSpec] = []
        for c in pod.spec?.initContainers ?? [] {
            let spec = try await buildContainerSpec(c)
            initContainerSpecs.append(spec)
        }

        // 通常コンテナ
        var containerSpecs: [ContainerSpec] = []
        for c in pod.spec?.containers ?? [] {
            let spec = try await buildContainerSpec(c)
            containerSpecs.append(spec)
        }

        // resources 合計
        var cpus = 1
        var memoryBytes: Int64 = 512 * 1024 * 1024
        for c in pod.spec?.containers ?? [] {
            if let cpuStr = c.resources?.requests?["cpu"]?.description {
                cpus = max(cpus, parseCPU(cpuStr))
            }
            if let memStr = c.resources?.requests?["memory"]?.description {
                memoryBytes = max(memoryBytes, parseMemory(memStr))
            }
        }

        // restartPolicy
        let restartPolicy: RestartPolicy
        switch pod.spec?.restartPolicy ?? "Always" {
        case "OnFailure": restartPolicy = .onFailure
        case "Never":     restartPolicy = .never
        default:          restartPolicy = .always
        }

        // dnsPolicy
        let dnsPolicy: DNSPolicy
        switch pod.spec?.dnsPolicy ?? "ClusterFirst" {
        case "ClusterFirstWithHostNet": dnsPolicy = .clusterFirstWithHostNet
        case "Default":                 dnsPolicy = .default
        case "None":                    dnsPolicy = .none
        default:                        dnsPolicy = .clusterFirst
        }

        // dnsConfig (spec.dnsConfig は任意)
        let dnsConfigSpec = pod.spec?.dnsConfig
        let dnsOptions: [String] = (dnsConfigSpec?.options ?? []).compactMap { opt in
            guard let name = opt.name, !name.isEmpty else { return nil }
            if let value = opt.value, !value.isEmpty {
                return "\(name) \(value)"
            }
            return name
        }
        let dnsConfig = PodDNSConfig(
            nameservers: dnsConfigSpec?.nameservers ?? [],
            searches: dnsConfigSpec?.searches ?? [],
            options: dnsOptions
        )

        return PodSpec(
            uid: uid,
            namespace: namespace,
            name: name,
            initContainers: initContainerSpecs,
            containers: containerSpecs,
            volumes: podVolumeSpecs,
            cpus: cpus,
            memoryBytes: memoryBytes,
            restartPolicy: restartPolicy,
            dnsPolicy: dnsPolicy,
            dnsConfig: dnsConfig
        )
    }

    // MARK: - Private: volume 実体化

    private func materializeConfigMap(
        _ cm: core.v1.ConfigMap,
        to dir: String,
        items: [core.v1.KeyToPath]?
    ) throws {
        let data = cm.data ?? [:]
        // binaryData は base64 エンコード済みの文字列として格納されている
        let binaryData = cm.binaryData ?? [:]

        if let items, !items.isEmpty {
            for item in items {
                let dest = "\(dir)/\(item.path)"
                let destDir = (dest as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                if let value = data[item.key] {
                    try value.write(toFile: dest, atomically: true, encoding: .utf8)
                } else if let b64 = binaryData[item.key],
                          let decoded = Data(base64Encoded: b64) {
                    try decoded.write(to: URL(fileURLWithPath: dest))
                }
                try setFilePermissions(path: dest, mode: item.mode ?? 0o644, readOnly: true)
            }
        } else {
            for (key, value) in data {
                let dest = "\(dir)/\(key)"
                try value.write(toFile: dest, atomically: true, encoding: .utf8)
                try setFilePermissions(path: dest, mode: 0o644, readOnly: true)
            }
            for (key, b64) in binaryData {
                let dest = "\(dir)/\(key)"
                if let decoded = Data(base64Encoded: b64) {
                    try decoded.write(to: URL(fileURLWithPath: dest))
                }
                try setFilePermissions(path: dest, mode: 0o644, readOnly: true)
            }
        }
    }

    private func materializeSecret(
        _ secret: core.v1.Secret,
        to dir: String,
        items: [core.v1.KeyToPath]?
    ) throws {
        // Secret.data は base64 エンコード済み文字列 (Kubernetes wire format をそのまま保持)。
        // Secret.stringData は平文。stringData が優先。
        // ファイルへは base64 デコードしたバイナリとして書く (バイナリ Secret もサポート)。
        // stringData エントリは UTF-8 Data として書く。
        var mergedData: [String: Data] = [:]
        for (k, b64) in secret.data ?? [:] {
            if let data = Data(base64Encoded: b64) {
                mergedData[k] = data
            }
        }
        for (k, v) in secret.stringData ?? [:] {
            mergedData[k] = Data(v.utf8)  // stringData は平文 — 上書き優先
        }

        if let items, !items.isEmpty {
            for item in items {
                let dest = "\(dir)/\(item.path)"
                let destDir = (dest as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                if let data = mergedData[item.key] {
                    try data.write(to: URL(fileURLWithPath: dest))
                }
                try setFilePermissions(path: dest, mode: item.mode ?? 0o600, readOnly: true)
            }
        } else {
            for (key, data) in mergedData {
                let dest = "\(dir)/\(key)"
                try data.write(to: URL(fileURLWithPath: dest))
                try setFilePermissions(path: dest, mode: 0o600, readOnly: true)
            }
        }
    }

    private func materializeDownwardAPI(
        _ daVol: core.v1.DownwardAPIVolumeSource,
        to dir: String,
        pod: core.v1.Pod,
        podIP: String,
        nodeName: String,
        resolveFieldRef: (String) throws -> String
    ) throws {
        for item in daVol.items ?? [] {
            let dest = "\(dir)/\(item.path)"
            let destDir = (dest as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
            var value = ""
            if let fieldRef = item.fieldRef {
                value = try resolveFieldRef(fieldRef.fieldPath)
            } else if let resourceFieldRef = item.resourceFieldRef {
                // resourceFieldRef in volume は Pod レベルなので最初のコンテナのリソースを使う
                let firstContainer = pod.spec?.containers.first
                switch resourceFieldRef.resource {
                case "limits.cpu":
                    value = firstContainer?.resources?.limits?["cpu"]?.description ?? "0"
                case "limits.memory":
                    value = firstContainer?.resources?.limits?["memory"]?.description ?? "0"
                case "requests.cpu":
                    value = firstContainer?.resources?.requests?["cpu"]?.description ?? "0"
                case "requests.memory":
                    value = firstContainer?.resources?.requests?["memory"]?.description ?? "0"
                default:
                    throw ResolveError.resourceFieldRefUnsupported(resource: resourceFieldRef.resource)
                }
            }
            try value.write(toFile: dest, atomically: true, encoding: .utf8)
            try setFilePermissions(path: dest, mode: item.mode ?? 0o644, readOnly: true)
        }
    }

    private func materializeProjected(
        _ projVol: core.v1.ProjectedVolumeSource,
        to dir: String,
        pod: core.v1.Pod,
        podIP: String,
        saTokens: [String: String],
        fetchConfigMap: (String) async throws -> core.v1.ConfigMap,
        fetchSecret: (String) async throws -> core.v1.Secret,
        resolveFieldRef: (String) throws -> String
    ) async throws {
        for source in projVol.sources ?? [] {
            if let cmProj = source.configMap {
                let cmName = cmProj.name ?? ""
                do {
                    let cm = try await fetchConfigMap(cmName)
                    try materializeConfigMap(cm, to: dir, items: cmProj.items)
                } catch ResolveError.configMapNotFound where cmProj.optional == true {
                    logger.debug("Resolver: optional projected ConfigMap not found, skipping",
                                 metadata: ["name": .string(cmName)])
                }

            } else if let secretProj = source.secret {
                let secretName = secretProj.name ?? ""
                do {
                    let secret = try await fetchSecret(secretName)
                    try materializeSecret(secret, to: dir, items: secretProj.items)
                } catch ResolveError.secretNotFound where secretProj.optional == true {
                    logger.debug("Resolver: optional projected Secret not found, skipping",
                                 metadata: ["name": .string(secretName)])
                }

            } else if let daProj = source.downwardAPI {
                for item in daProj.items ?? [] {
                    let dest = "\(dir)/\(item.path)"
                    let destDir = (dest as NSString).deletingLastPathComponent
                    try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                    var value = ""
                    if let fieldRef = item.fieldRef {
                        value = try resolveFieldRef(fieldRef.fieldPath)
                    }
                    try value.write(toFile: dest, atomically: true, encoding: .utf8)
                    try setFilePermissions(path: dest, mode: item.mode ?? 0o644, readOnly: true)
                }

            } else if let saToken = source.serviceAccountToken {
                // ServiceAccount トークンは TokenRequest (#20) が生成する。
                // キーは audience 文字列。audience 未指定(nil)のとき空文字 "" を sentinel として使う。
                // TokenManager.issueTokens が saTokens を "" キーで格納するため一致させる(M12 修正)。
                let audience = saToken.audience ?? ""
                let tokenPath = saToken.path
                let dest = "\(dir)/\(tokenPath)"
                let destDir = (dest as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                if let token = saTokens[audience] {
                    try token.write(toFile: dest, atomically: true, encoding: .utf8)
                    try setFilePermissions(path: dest, mode: 0o600, readOnly: false)
                } else {
                    logger.warning("Resolver: SA token for audience '\(audience)' not available, writing empty",
                                   metadata: ["path": .string(dest)])
                    try "".write(toFile: dest, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    // MARK: - Private: helpers

    /// Secret.data の値 (base64 エンコード済み) を UTF-8 文字列にデコードする。
    /// env 用途向け。デコード失敗時は base64 文字列をそのまま返す (壊れたデータよりはマシ)。
    private func decodeSecretValue(_ b64: String) -> String {
        guard let data = Data(base64Encoded: b64),
              let str = String(data: data, encoding: .utf8) else {
            logger.warning("Resolver: Secret.data value is not valid base64-encoded UTF-8, using raw value")
            return b64
        }
        return str
    }

    private func setFilePermissions(path: String, mode: Int32, readOnly: Bool) throws {
        var attrs: [FileAttributeKey: Any] = [.posixPermissions: mode]
        if readOnly {
            attrs[.immutable] = false  // macOS の immutable flag は使わない (virtiofs 越しは別)
        }
        try FileManager.default.setAttributes(attrs, ofItemAtPath: path)
    }

    private func parseCPU(_ s: String) -> Int {
        if s.hasSuffix("m"), let m = Int(s.dropLast()) {
            return max(1, (m + 999) / 1000)
        }
        return Int(s) ?? 1
    }

    private func parseMemory(_ s: String) -> Int64 {
        let suffixes: [(String, Int64)] = [
            ("Ki", 1024), ("Mi", 1024 * 1024), ("Gi", 1024 * 1024 * 1024),
            ("K", 1000), ("M", 1000 * 1000), ("G", 1000 * 1000 * 1000),
        ]
        for (suffix, mult) in suffixes {
            if s.hasSuffix(suffix), let v = Int64(s.dropLast(suffix.count)) {
                return v * mult
            }
        }
        return Int64(s) ?? (512 * 1024 * 1024)
    }
}
