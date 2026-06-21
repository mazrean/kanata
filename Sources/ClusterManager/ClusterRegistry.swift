// Sources/ClusterManager/ClusterRegistry.swift
//
// Manages ClusterDescriptors by scanning cluster.json files under ~/.kanata/clusters/.
// The per-cluster cluster.json is the source of truth; no separate index file is maintained.
// Exclusive access is enforced via actor; concurrent multi-process access is out of scope (v1).

import Foundation

/// Actor that performs CRUD on `cluster.json` files under `~/.kanata/clusters/`.
///
/// - Each cluster persists its `ClusterDescriptor` as JSON at `<clustersRoot>/<name>/cluster.json`.
/// - `list()` detects cluster.json files by scanning subdirectories. No index file is maintained.
/// - All methods execute exclusively by virtue of being an actor (concurrent multi-process access is out of scope).
public actor ClusterRegistry {
    private let clustersRoot: String

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys, .prettyPrinted]
        return enc
    }()

    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    public init(clustersRoot: String = "\(NSHomeDirectory())/.kanata/clusters") {
        self.clustersRoot = clustersRoot
    }

    // MARK: - Read

    /// Returns `ClusterDescriptor` for all registered clusters.
    ///
    /// Returns an empty array if `clustersRoot` does not exist.
    /// Entries that fail to deserialize from cluster.json are skipped.
    public func list() throws -> [ClusterDescriptor] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: clustersRoot, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: clustersRoot)
        } catch {
            throw ClusterRegistryError.ioError(error)
        }

        var descriptors: [ClusterDescriptor] = []
        for entry in entries {
            let jsonPath = "\(clustersRoot)/\(entry)/cluster.json"
            guard fm.fileExists(atPath: jsonPath) else { continue }
            guard let data = fm.contents(atPath: jsonPath) else { continue }
            guard let descriptor = try? Self.decoder.decode(ClusterDescriptor.self, from: data) else {
                continue
            }
            descriptors.append(descriptor)
        }
        return descriptors
    }

    /// Returns the cluster with the given name, or `nil` if it does not exist.
    public func get(name: String) throws -> ClusterDescriptor? {
        let jsonPath = "\(clustersRoot)/\(name)/cluster.json"
        guard FileManager.default.fileExists(atPath: jsonPath) else {
            return nil
        }
        return try loadDescriptor(at: jsonPath)
    }

    // MARK: - Write

    /// Persists a new cluster.
    ///
    /// Throws `ClusterRegistryError.alreadyExists` if `cluster.json` already exists.
    public func add(_ descriptor: ClusterDescriptor) throws {
        let dir = "\(clustersRoot)/\(descriptor.name)"
        let jsonPath = "\(dir)/cluster.json"
        let fm = FileManager.default

        if fm.fileExists(atPath: jsonPath) {
            throw ClusterRegistryError.alreadyExists(descriptor.name)
        }

        // Create the directory if it does not yet exist
        if !fm.fileExists(atPath: dir) {
            do {
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            } catch {
                throw ClusterRegistryError.ioError(error)
            }
        }

        try writeDescriptor(descriptor, to: jsonPath)
    }

    /// Updates cluster metadata (e.g., status change, subnet overwrite).
    ///
    /// Throws `ClusterRegistryError.notFound` if `cluster.json` does not exist.
    public func update(_ descriptor: ClusterDescriptor) throws {
        let jsonPath = "\(clustersRoot)/\(descriptor.name)/cluster.json"
        guard FileManager.default.fileExists(atPath: jsonPath) else {
            throw ClusterRegistryError.notFound(descriptor.name)
        }
        try writeDescriptor(descriptor, to: jsonPath)
    }

    /// Removes a cluster.
    ///
    /// Deletes only `cluster.json`. Directory removal is handled by `ClusterLifecycle`.
    /// Throws `ClusterRegistryError.notFound` if `cluster.json` does not exist.
    public func remove(name: String) throws {
        let jsonPath = "\(clustersRoot)/\(name)/cluster.json"
        let fm = FileManager.default
        guard fm.fileExists(atPath: jsonPath) else {
            throw ClusterRegistryError.notFound(name)
        }
        do {
            try fm.removeItem(atPath: jsonPath)
        } catch {
            throw ClusterRegistryError.ioError(error)
        }
    }

    // MARK: - Private helpers

    private func loadDescriptor(at path: String) throws -> ClusterDescriptor {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ClusterRegistryError.ioError(
                CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
            )
        }
        do {
            return try Self.decoder.decode(ClusterDescriptor.self, from: data)
        } catch {
            throw ClusterRegistryError.ioError(error)
        }
    }

    private func writeDescriptor(_ descriptor: ClusterDescriptor, to path: String) throws {
        let data: Data
        do {
            data = try Self.encoder.encode(descriptor)
        } catch {
            throw ClusterRegistryError.ioError(error)
        }
        guard FileManager.default.createFile(atPath: path, contents: data) else {
            throw ClusterRegistryError.ioError(
                CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: path])
            )
        }
    }
}

// MARK: - Error types

/// Errors thrown by `ClusterRegistry`.
public enum ClusterRegistryError: Error {
    /// A cluster.json with the same name already exists.
    case alreadyExists(String)
    /// A cluster.json with the specified name does not exist.
    case notFound(String)
    /// A filesystem operation failed.
    case ioError(Swift.Error)
}
