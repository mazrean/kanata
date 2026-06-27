// StaticPodSource — watches the static pod manifest directory and supplies Pod events to PodController.
//
// Responsibilities:
//   - Monitors the manifest directory (--static-pod-path) using DispatchSource + polling
//   - Parses YAML / JSON files (*.yaml, *.yml, *.json) into core.v1.Pod
//   - Streams manifest changes (add/modify/delete) as StaticPodEvents via AsyncStream
//   - Generates a stable UID from the SHA-256 of the manifest content
//   - Best-effort POSTs mirror pods to the apiserver once it becomes available
//
// Watch strategy:
//   Adopts 20-second interval polling, same as kubelet.
//   DispatchSource.makeFileSystemObjectSource detects directory changes immediately,
//   triggering a scan right away. Polling at 20 s acts as a fallback.
//
// Network strategy: ADR-0014 option B (vmnet fixed IP)
//   - Fixed IP is specified via the `kanata.io/static-pod-ip` annotation in the manifest.
//   - PodController reads that annotation and injects it into PodSpec.podIP.
//
// Mirror pod annotation rules:
//   kubernetes.io/config.mirror: <stable-uid>
//   kubernetes.io/config.source: file
//   kubernetes.io/config.hash:   <sha256-hex-of-manifest-bytes>
//
// Reference: docs/adr/0014-static-pods-and-self-hosted-control-plane.md

import CryptoKit
import Foundation
import KanataCore
import Logging
import SwiftkubeModel
import Yams

// MARK: - StaticPodEventSource protocol

/// Contract for the event stream that a static pod source provides to PodController.
/// Defined as a separate type to distinguish it from apiserver-originated PodWatchEvents.
public protocol StaticPodEventSource: Sendable {
    /// Stream of static pod events. Terminates on task cancellation.
    var events: AsyncStream<StaticPodEvent> { get }
}

// MARK: - StaticPodEvent

/// Events sent from StaticPodSource to PodController.
public enum StaticPodEvent: Sendable {
    /// A manifest was added or modified.
    case upserted(core.v1.Pod)
    /// A manifest was deleted. Only the uid is passed (the Pod object may already be gone).
    case removed(uid: String)
}

// MARK: - MirrorPodClient protocol

/// Minimal API used by StaticPodSource to POST/DELETE mirror pods.
/// Implemented as a thin wrapper around RawRestClient.
public protocol MirrorPodClient: Sendable {
    func createPod(namespace: String, _ pod: core.v1.Pod) async throws -> core.v1.Pod
    func deletePod(namespace: String, name: String) async throws
}

// MARK: - StaticPodSource

/// Watches the manifest directory and generates static pod events.
///
/// When the apiserver is available, manages mirror pods on a best-effort basis.
/// Calling `run()` starts the watch. Stops on task cancellation.
public actor StaticPodSource: StaticPodEventSource {

    // MARK: Configuration

    private let manifestDir: String
    private let nodeName: String
    /// Namespace in which mirror pods are registered.
    private let mirrorNamespace: String
    private let mirrorClient: (any MirrorPodClient)?
    private let logger: Logger

    // MARK: State

    /// uid → (file path, file last-modification date)
    private var knownManifests: [String: (path: String, modDate: Date)] = [:]
    /// uid → current mirror pod name (non-nil only after a successful POST)
    private var mirrorPodNames: [String: String] = [:]

    // MARK: Polling interval

    private let pollInterval: Duration = .seconds(20)

    // MARK: Event stream

    private let _continuation: AsyncStream<StaticPodEvent>.Continuation
    public let events: AsyncStream<StaticPodEvent>

    // MARK: - Initialization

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

    /// Starts watching the manifest directory. Stops on task cancellation.
    ///
    /// Performs a full scan of existing manifests at startup, then receives incremental
    /// changes via DispatchSource + polling.
    public func run() async {
        logger.info(
            "StaticPodSource: starting",
            metadata: ["dir": .string(manifestDir)])

        // Create the manifest directory if it does not exist.
        try? FileManager.default.createDirectory(
            atPath: manifestDir, withIntermediateDirectories: true)

        // Detect directory changes with DispatchSource and scan immediately on change.
        // Bridge notifications from DispatchSource's DispatchQueue to the actor side via AsyncStream.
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
            logger.warning(
                "StaticPodSource: could not open manifest dir for FSEvents, using polling only",
                metadata: ["dir": .string(manifestDir)])
        }

        defer {
            dispatchSource?.cancel()
            triggerContinuation.finish()
            _continuation.finish()
        }

        // Initial full scan
        await scan()

        // Run DispatchSource trigger monitoring + polling concurrently.
        await withTaskGroup(of: Void.self) { group in
            // Immediate trigger from DispatchSource
            group.addTask { [weak self] in
                for await _ in triggerStream {
                    guard !Task.isCancelled else { break }
                    await self?.scan()
                }
            }
            // Fallback polling at 20-second intervals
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

    // MARK: - Scanning

    /// Scans the entire manifest directory and emits diff events.
    private func scan() async {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: manifestDir) else {
            logger.warning(
                "StaticPodSource: cannot list manifest dir",
                metadata: ["dir": .string(manifestDir)])
            return
        }

        var scannedUIDs: Set<String> = []

        for filename in contents {
            guard isSupportedExtension(filename) else { continue }
            let fullPath = (manifestDir as NSString).appendingPathComponent(filename)

            // Read the file's last-modification date.
            let attrs = try? fm.attributesOfItem(atPath: fullPath)
            let modDate = (attrs?[.modificationDate] as? Date) ?? Date.distantPast

            // Read and parse the manifest.
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)) else {
                logger.warning(
                    "StaticPodSource: cannot read manifest",
                    metadata: ["path": .string(fullPath)])
                continue
            }

            guard var pod = StaticPodManifestParser.parse(data, logger: logger) else {
                logger.warning(
                    "StaticPodSource: manifest parse failed",
                    metadata: ["path": .string(fullPath)])
                continue
            }

            let uid = Self.stableUID(for: data)
            let hash = Self.manifestHash(data)
            scannedUIDs.insert(uid)

            // Inject kanata static pod annotations into metadata.
            if pod.metadata == nil {
                pod.metadata = meta.v1.ObjectMeta()
            }
            var annotations = pod.metadata?.annotations ?? [:]
            annotations[MirrorAnnotation.source] = "file"
            annotations[MirrorAnnotation.hash] = hash
            // Flag to inform PodController that this is a static pod.
            annotations["kanata.io/static-pod"] = "true"
            pod.metadata?.uid = uid
            pod.metadata?.annotations = annotations
            // Inject nodeName (not via apiserver, so it is fixed to this node).
            pod.spec?.nodeName = nodeName

            // Emit an event if there has been a change.
            let existing = knownManifests[uid]
            if existing == nil || existing?.modDate != modDate {
                knownManifests[uid] = (path: fullPath, modDate: modDate)
                logger.info(
                    "StaticPodSource: upserted",
                    metadata: [
                        "uid": .string(uid),
                        "name": .string(pod.metadata?.name ?? ""),
                        "path": .string(fullPath),
                    ])
                _continuation.yield(.upserted(pod))

                // Register/update the mirror pod on a best-effort basis.
                await upsertMirrorPod(pod: pod, uid: uid, hash: hash)
            }
        }

        // Detect deleted manifests.
        for (uid, entry) in knownManifests where !scannedUIDs.contains(uid) {
            knownManifests.removeValue(forKey: uid)
            logger.info(
                "StaticPodSource: removed",
                metadata: ["uid": .string(uid), "path": .string(entry.path)])
            _continuation.yield(.removed(uid: uid))

            // Delete the mirror pod on a best-effort basis.
            await deleteMirrorPod(uid: uid)
        }
    }

    // MARK: - Mirror pod management

    private func upsertMirrorPod(pod: core.v1.Pod, uid: String, hash: String) async {
        guard let client = mirrorClient,
            let name = pod.metadata?.name
        else { return }

        let mirrorName = Self.mirrorPodName(staticPodName: name, nodeName: nodeName)

        // Delete the existing mirror pod before recreating it.
        // (M13 uses a simple DELETE + POST. Can be migrated to PATCH in the future.)
        if let existingName = mirrorPodNames[uid] {
            do {
                try await client.deletePod(namespace: mirrorNamespace, name: existingName)
            } catch {
                logger.warning(
                    "StaticPodSource: mirror pod delete failed (ignored)",
                    metadata: [
                        "name": .string(existingName),
                        "error": .string("\(error)"),
                    ])
            }
        }

        // Build the mirror pod.
        var mirrorPod = pod
        var annotations = mirrorPod.metadata?.annotations ?? [:]
        annotations[MirrorAnnotation.mirror] = uid
        mirrorPod.metadata?.annotations = annotations
        mirrorPod.metadata?.name = mirrorName
        mirrorPod.metadata?.namespace = mirrorNamespace
        // UID / resourceVersion for the mirror pod are assigned by the apiserver.
        mirrorPod.metadata?.uid = nil
        mirrorPod.metadata?.resourceVersion = nil

        do {
            let created = try await client.createPod(namespace: mirrorNamespace, mirrorPod)
            mirrorPodNames[uid] = created.metadata?.name ?? mirrorName
            logger.info(
                "StaticPodSource: mirror pod created",
                metadata: ["name": .string(mirrorName)])
        } catch {
            logger.warning(
                "StaticPodSource: mirror pod create failed (best-effort, ignored)",
                metadata: [
                    "name": .string(mirrorName),
                    "error": .string("\(error)"),
                ])
        }
    }

    private func deleteMirrorPod(uid: String) async {
        guard let client = mirrorClient,
            let mirrorName = mirrorPodNames[uid]
        else { return }
        mirrorPodNames.removeValue(forKey: uid)

        do {
            try await client.deletePod(namespace: mirrorNamespace, name: mirrorName)
            logger.info(
                "StaticPodSource: mirror pod deleted",
                metadata: ["name": .string(mirrorName)])
        } catch {
            logger.warning(
                "StaticPodSource: mirror pod delete failed (best-effort, ignored)",
                metadata: [
                    "name": .string(mirrorName),
                    "error": .string("\(error)"),
                ])
        }
    }

    // MARK: - File extension filter

    private func isSupportedExtension(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ext == "yaml" || ext == "yml" || ext == "json"
    }

    // MARK: - Stable UID / hash utilities

    /// Generates a deterministic UID (UUID format) from manifest bytes.
    ///
    /// Interprets the first 16 bytes of SHA-256(manifestBytes) as an RFC 4122 UUID byte sequence
    /// and converts it to a string. Returns the same UID as long as the manifest content is identical.
    public static func stableUID(for manifestBytes: Data) -> String {
        let digest = SHA256.hash(data: manifestBytes)
        var bytes = Array(digest.prefix(16))
        // Set the RFC 4122 variant / version fields.
        bytes[6] = (bytes[6] & 0x0F) | 0x50  // version = 5 (name-based)
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // variant = RFC 4122
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        // Format as 8-4-4-4-12 UUID.
        let i8 = hex.index(hex.startIndex, offsetBy: 8)
        let i12 = hex.index(hex.startIndex, offsetBy: 12)
        let i16 = hex.index(hex.startIndex, offsetBy: 16)
        let i20 = hex.index(hex.startIndex, offsetBy: 20)
        return "\(hex[hex.startIndex..<i8])-\(hex[i8..<i12])-\(hex[i12..<i16])-\(hex[i16..<i20])-\(hex[i20...])"
    }

    /// SHA-256 hex string of the manifest bytes. Used for `kubernetes.io/config.hash`.
    public static func manifestHash(_ manifestBytes: Data) -> String {
        let digest = SHA256.hash(data: manifestBytes)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Mirror pod naming convention

    /// Returns the metadata.name for a mirror pod.
    ///
    /// kubelet-compatible: `<static-pod-name>-<nodeName>`
    public static func mirrorPodName(staticPodName: String, nodeName: String) -> String {
        "\(staticPodName)-\(nodeName)"
    }

    // MARK: - Mirror pod annotation constants

    public enum MirrorAnnotation {
        /// Indicates that this is a mirror pod. Value is the stable UID.
        public static let mirror = "kubernetes.io/config.mirror"
        /// Type of the manifest source. Value is "file".
        public static let source = "kubernetes.io/config.source"
        /// SHA-256 hash of the manifest.
        public static let hash = "kubernetes.io/config.hash"
    }
}

// MARK: - StaticPodManifestParser

/// Helper that parses YAML / JSON manifests into core.v1.Pod.
///
/// - `.yaml` / `.yml`: decoded with Yams's `YAMLDecoder`
/// - `.json`: decoded with Foundation's `JSONDecoder`
/// - Both are attempted and the first success is returned.
public struct StaticPodManifestParser {

    /// Converts manifest bytes to a core.v1.Pod.
    ///
    /// Returns nil on parse failure. The caller is responsible for emitting a warning via the logger.
    public static func parse(_ data: Data, logger: Logger) -> core.v1.Pod? {
        // YAMLDecoder is not Sendable, so create a new instance each time rather than storing it statically.
        // Since Yams treats JSON as a superset of YAML, trying the YAML decoder first also handles JSON.
        if let pod = try? YAMLDecoder().decode(core.v1.Pod.self, from: data) {
            return pod
        }
        // Fallback: JSON decoder (only if Yams failed)
        let jsonDecoder = JSONDecoder()
        jsonDecoder.dateDecodingStrategy = .iso8601
        if let pod = try? jsonDecoder.decode(core.v1.Pod.self, from: data) {
            return pod
        }
        if let preview = String(data: data.prefix(200), encoding: .utf8) {
            logger.warning(
                "StaticPodManifestParser: failed to parse manifest",
                metadata: ["preview": .string(preview)])
        }
        return nil
    }
}
