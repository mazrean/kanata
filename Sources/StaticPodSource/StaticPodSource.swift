// StaticPodSource — static pod manifest ディレクトリを監視し PodController に Pod イベントを供給する。
//
// 責務:
//   - manifest ディレクトリ (--static-pod-path) を DispatchSource + ポーリングで監視する
//   - YAML / JSON ファイル (*.yaml, *.yml, *.json) を core.v1.Pod にパースする
//   - manifest の変化 (追加/変更/削除) を StaticPodEvent として AsyncStream に流す
//   - manifest コンテンツの SHA-256 から安定 UID を生成する
//   - apiserver が利用可能になったら mirror pod を best-effort で POST する
//
// 監視方式:
//   kubelet と同様に 20s 間隔のポーリングを採用する。
//   DispatchSource.makeFileSystemObjectSource でディレクトリ変更を即時検知し、
//   変更があればすぐにスキャンを実行する。ポーリングは 20s でフォールバック。
//
// ネットワーク方式: ADR-0014 案 B(vmnet 固定 IP)
//   - manifest の `kanata.io/static-pod-ip` アノテーションで固定 IP を指定する
//   - PodController がそのアノテーションを読んで PodSpec.podIP に注入する
//
// mirror pod アノテーション規則:
//   kubernetes.io/config.mirror: <stable-uid>
//   kubernetes.io/config.source: file
//   kubernetes.io/config.hash:   <sha256-hex-of-manifest-bytes>
//
// 参照: docs/adr/0014-static-pods-and-self-hosted-control-plane.md

import CryptoKit
import Foundation
import KanataCore
import Logging
import SwiftkubeModel
import Yams

// MARK: - StaticPodEventSource プロトコル

/// static pod ソースが PodController に提供するイベントストリームの契約。
/// apiserver 由来の PodWatchEvent と区別するために独立した型を定義する。
public protocol StaticPodEventSource: Sendable {
    /// static pod イベントのストリーム。タスクキャンセルで終了する。
    var events: AsyncStream<StaticPodEvent> { get }
}

// MARK: - StaticPodEvent

/// StaticPodSource が PodController へ送るイベント。
public enum StaticPodEvent: Sendable {
    /// manifest が追加または変更された。
    case upserted(core.v1.Pod)
    /// manifest が削除された。uid のみ渡す(Pod オブジェクトは既に消えている場合がある)。
    case removed(uid: String)
}

// MARK: - MirrorPodClient プロトコル

/// StaticPodSource が mirror pod を POST/DELETE するための最小 API。
/// RawRestClient を薄くラップして実装する。
public protocol MirrorPodClient: Sendable {
    func createPod(namespace: String, _ pod: core.v1.Pod) async throws -> core.v1.Pod
    func deletePod(namespace: String, name: String) async throws
}

// MARK: - StaticPodSource

/// manifest ディレクトリを監視して static pod イベントを生成する。
///
/// apiserver が利用可能な場合は mirror pod を best-effort で管理する。
/// `run()` を呼ぶと監視が開始される。タスクキャンセルで停止する。
public actor StaticPodSource: StaticPodEventSource {

    // MARK: 設定

    private let manifestDir: String
    private let nodeName: String
    /// mirror pod を登録する namespace。
    private let mirrorNamespace: String
    private let mirrorClient: (any MirrorPodClient)?
    private let logger: Logger

    // MARK: 状態

    /// uid → (ファイルパス, ファイルの最終更新日時)
    private var knownManifests: [String: (path: String, modDate: Date)] = [:]
    /// uid → 現在の mirror pod name (POST 済みのみ non-nil)
    private var mirrorPodNames: [String: String] = [:]

    // MARK: ポーリング間隔

    private let pollInterval: Duration = .seconds(20)

    // MARK: イベントストリーム

    private let _continuation: AsyncStream<StaticPodEvent>.Continuation
    public let events: AsyncStream<StaticPodEvent>

    // MARK: - 初期化

    public init(
        manifestDir: String,
        nodeName: String,
        mirrorNamespace: String = "kube-system",
        mirrorClient: (any MirrorPodClient)? = nil,
        logger: Logger
    ) {
        self.manifestDir = manifestDir
        self.nodeName = nodeName
        self.mirrorNamespace = mirrorNamespace
        self.mirrorClient = mirrorClient
        self.logger = logger

        let (stream, continuation) = AsyncStream<StaticPodEvent>.makeStream()
        self.events = stream
        self._continuation = continuation
    }

    // MARK: - Public API

    /// manifest ディレクトリの監視を開始する。タスクキャンセルで停止。
    ///
    /// 起動時に既存 manifest を全件スキャンし、その後 DispatchSource + ポーリングで差分を受け取る。
    public func run() async {
        logger.info("StaticPodSource: starting",
                    metadata: ["dir": .string(manifestDir)])

        // manifest ディレクトリがなければ作成する
        try? FileManager.default.createDirectory(
            atPath: manifestDir, withIntermediateDirectories: true)

        // DispatchSource でディレクトリ変更を検知し、変更があればすぐにスキャンする。
        // AsyncStream で DispatchSource の DispatchQueue → actor 側に通知を橋渡しする。
        let (triggerStream, triggerContinuation) = AsyncStream<Void>.makeStream()

        let fd = open(manifestDir, O_EVTONLY)
        var dispatchSource: DispatchSourceFileSystemObject? = nil
        if fd >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .link],
                queue: .global(qos: .utility)
            )
            src.setEventHandler {
                triggerContinuation.yield(())
            }
            src.setCancelHandler {
                close(fd)
            }
            src.resume()
            dispatchSource = src
        } else {
            logger.warning("StaticPodSource: could not open manifest dir for FSEvents, using polling only",
                           metadata: ["dir": .string(manifestDir)])
        }

        defer {
            dispatchSource?.cancel()
            triggerContinuation.finish()
            _continuation.finish()
        }

        // 初回フルスキャン
        await scan()

        // DispatchSource トリガー監視 + ポーリング を並行実行
        await withTaskGroup(of: Void.self) { group in
            // DispatchSource からの即時トリガー
            group.addTask { [weak self] in
                for await _ in triggerStream {
                    guard !Task.isCancelled else { break }
                    await self?.scan()
                }
            }
            // 20s 間隔のフォールバックポーリング
            group.addTask { [weak self] in
                let interval: Duration = .seconds(20)
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    await self?.scan()
                }
            }
            await group.waitForAll()
        }

        logger.info("StaticPodSource: stopped")
    }

    // MARK: - スキャン

    /// manifest ディレクトリを全件スキャンして差分イベントを発行する。
    private func scan() async {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: manifestDir) else {
            logger.warning("StaticPodSource: cannot list manifest dir",
                           metadata: ["dir": .string(manifestDir)])
            return
        }

        var scannedUIDs: Set<String> = []

        for filename in contents {
            guard isSupportedExtension(filename) else { continue }
            let fullPath = (manifestDir as NSString).appendingPathComponent(filename)

            // ファイルの更新日時を取得する
            let attrs = try? fm.attributesOfItem(atPath: fullPath)
            let modDate = (attrs?[.modificationDate] as? Date) ?? Date.distantPast

            // manifest を読んでパースする
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)) else {
                logger.warning("StaticPodSource: cannot read manifest",
                               metadata: ["path": .string(fullPath)])
                continue
            }

            guard var pod = StaticPodManifestParser.parse(data, logger: logger) else {
                logger.warning("StaticPodSource: manifest parse failed",
                               metadata: ["path": .string(fullPath)])
                continue
            }

            let uid = Self.stableUID(for: data)
            let hash = Self.manifestHash(data)
            scannedUIDs.insert(uid)

            // metadata に kanata static pod アノテーションを注入する
            if pod.metadata == nil {
                pod.metadata = meta.v1.ObjectMeta()
            }
            var annotations = pod.metadata?.annotations ?? [:]
            annotations[MirrorAnnotation.source] = "file"
            annotations[MirrorAnnotation.hash] = hash
            // static pod であることを PodController に伝えるフラグ
            annotations["kanata.io/static-pod"] = "true"
            pod.metadata?.uid = uid
            pod.metadata?.annotations = annotations
            // nodeName を注入する(apiserver 経由ではないので自分自身のノードに固定)
            pod.spec?.nodeName = nodeName

            // 変化があればイベントを発行する
            let existing = knownManifests[uid]
            if existing == nil || existing?.modDate != modDate {
                knownManifests[uid] = (path: fullPath, modDate: modDate)
                logger.info("StaticPodSource: upserted",
                            metadata: ["uid": .string(uid),
                                       "name": .string(pod.metadata?.name ?? ""),
                                       "path": .string(fullPath)])
                _continuation.yield(.upserted(pod))

                // mirror pod を best-effort で登録/更新する
                await upsertMirrorPod(pod: pod, uid: uid, hash: hash)
            }
        }

        // 削除された manifest を検出する
        for (uid, entry) in knownManifests where !scannedUIDs.contains(uid) {
            knownManifests.removeValue(forKey: uid)
            logger.info("StaticPodSource: removed",
                        metadata: ["uid": .string(uid), "path": .string(entry.path)])
            _continuation.yield(.removed(uid: uid))

            // mirror pod を best-effort で削除する
            await deleteMirrorPod(uid: uid)
        }
    }

    // MARK: - mirror pod 管理

    private func upsertMirrorPod(pod: core.v1.Pod, uid: String, hash: String) async {
        guard let client = mirrorClient,
              let name = pod.metadata?.name else { return }

        let mirrorName = Self.mirrorPodName(staticPodName: name, nodeName: nodeName)

        // 既存 mirror pod を削除してから再作成する
        // (M13 では DELETE + POST の簡易実装。将来 PATCH に移行してよい)
        if let existingName = mirrorPodNames[uid] {
            do {
                try await client.deletePod(namespace: mirrorNamespace, name: existingName)
            } catch {
                logger.warning("StaticPodSource: mirror pod delete failed (ignored)",
                               metadata: ["name": .string(existingName),
                                          "error": .string("\(error)")])
            }
        }

        // mirror pod を構築する
        var mirrorPod = pod
        var annotations = mirrorPod.metadata?.annotations ?? [:]
        annotations[MirrorAnnotation.mirror] = uid
        mirrorPod.metadata?.annotations = annotations
        mirrorPod.metadata?.name = mirrorName
        mirrorPod.metadata?.namespace = mirrorNamespace
        // mirror pod の UID / resourceVersion は apiserver が採番する
        mirrorPod.metadata?.uid = nil
        mirrorPod.metadata?.resourceVersion = nil

        do {
            let created = try await client.createPod(namespace: mirrorNamespace, mirrorPod)
            mirrorPodNames[uid] = created.metadata?.name ?? mirrorName
            logger.info("StaticPodSource: mirror pod created",
                        metadata: ["name": .string(mirrorName)])
        } catch {
            logger.warning("StaticPodSource: mirror pod create failed (best-effort, ignored)",
                           metadata: ["name": .string(mirrorName),
                                      "error": .string("\(error)")])
        }
    }

    private func deleteMirrorPod(uid: String) async {
        guard let client = mirrorClient,
              let mirrorName = mirrorPodNames[uid] else { return }
        mirrorPodNames.removeValue(forKey: uid)

        do {
            try await client.deletePod(namespace: mirrorNamespace, name: mirrorName)
            logger.info("StaticPodSource: mirror pod deleted",
                        metadata: ["name": .string(mirrorName)])
        } catch {
            logger.warning("StaticPodSource: mirror pod delete failed (best-effort, ignored)",
                           metadata: ["name": .string(mirrorName),
                                      "error": .string("\(error)")])
        }
    }

    // MARK: - ファイル拡張子フィルタ

    private func isSupportedExtension(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ext == "yaml" || ext == "yml" || ext == "json"
    }

    // MARK: - Static UID / hash ユーティリティ

    /// manifest バイト列から決定論的な UID(UUID 形式)を生成する。
    ///
    /// SHA-256(manifestBytes) の先頭 16 バイトを RFC 4122 UUID バイト列として解釈し
    /// 文字列化する。manifest 内容が同じである限り同一 UID を返す。
    public static func stableUID(for manifestBytes: Data) -> String {
        let digest = SHA256.hash(data: manifestBytes)
        var bytes = Array(digest.prefix(16))
        // RFC 4122 variant / version フィールドを設定する
        bytes[6] = (bytes[6] & 0x0F) | 0x50  // version = 5 (name-based)
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // variant = RFC 4122
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        // 8-4-4-4-12 の UUID 形式に整形する
        let i8  = hex.index(hex.startIndex, offsetBy: 8)
        let i12 = hex.index(hex.startIndex, offsetBy: 12)
        let i16 = hex.index(hex.startIndex, offsetBy: 16)
        let i20 = hex.index(hex.startIndex, offsetBy: 20)
        return "\(hex[hex.startIndex..<i8])-\(hex[i8..<i12])-\(hex[i12..<i16])-\(hex[i16..<i20])-\(hex[i20...])"
    }

    /// manifest バイト列の SHA-256 hex 文字列。`kubernetes.io/config.hash` に使う。
    public static func manifestHash(_ manifestBytes: Data) -> String {
        let digest = SHA256.hash(data: manifestBytes)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - mirror pod 名採番規則

    /// mirror pod の metadata.name を返す。
    ///
    /// kubelet 準拠: `<static-pod-name>-<nodeName>`
    public static func mirrorPodName(staticPodName: String, nodeName: String) -> String {
        "\(staticPodName)-\(nodeName)"
    }

    // MARK: - mirror pod アノテーション定数

    public enum MirrorAnnotation {
        /// mirror pod であることを示す。値は stable UID。
        public static let mirror = "kubernetes.io/config.mirror"
        /// マニフェストソースの種別。値は "file"。
        public static let source = "kubernetes.io/config.source"
        /// マニフェストの SHA-256 ハッシュ。
        public static let hash = "kubernetes.io/config.hash"
    }
}

// MARK: - StaticPodManifestParser

/// YAML / JSON 形式の manifest を core.v1.Pod にパースするヘルパー。
///
/// - `.yaml` / `.yml`: Yams の `YAMLDecoder` でデコードする
/// - `.json`: Foundation の `JSONDecoder` でデコードする
/// - どちらも試みて最初に成功したものを返す
public struct StaticPodManifestParser {

    /// manifest バイト列を core.v1.Pod に変換する。
    ///
    /// パース失敗時は nil を返す。呼び出し元がロガーに警告を出すこと。
    public static func parse(_ data: Data, logger: Logger) -> core.v1.Pod? {
        // YAMLDecoder は Sendable ではないため static 変数に保持せず都度生成する。
        // Yams は JSON も YAML のスーパーセットとして解釈できるため、
        // YAML デコーダを先に試みれば JSON も正しく処理できる。
        if let pod = try? YAMLDecoder().decode(core.v1.Pod.self, from: data) {
            return pod
        }
        // フォールバック: JSON デコーダ(Yams が失敗した場合のみ)
        let jsonDecoder = JSONDecoder()
        jsonDecoder.dateDecodingStrategy = .iso8601
        if let pod = try? jsonDecoder.decode(core.v1.Pod.self, from: data) {
            return pod
        }
        if let preview = String(data: data.prefix(200), encoding: .utf8) {
            logger.warning("StaticPodManifestParser: failed to parse manifest",
                           metadata: ["preview": .string(preview)])
        }
        return nil
    }
}
