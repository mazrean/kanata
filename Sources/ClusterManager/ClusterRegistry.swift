// Sources/ClusterManager/ClusterRegistry.swift
//
// ~/.kanata/clusters/ 配下の cluster.json を走査して ClusterDescriptor を管理する。
// per-cluster cluster.json を正とする。別途 index ファイルは持たない。
// actor で排他制御し、マルチプロセス同時アクセスは考慮外(v1)。

import Foundation

/// `~/.kanata/clusters/` 配下の `cluster.json` を CRUD する actor。
///
/// - 各クラスタは `<clustersRoot>/<name>/cluster.json` に `ClusterDescriptor` を JSON 永続化する。
/// - `list()` はサブディレクトリを走査して cluster.json を検出する。index ファイルは持たない。
/// - actor により全メソッドは排他実行される(マルチプロセス同時アクセスは考慮外)。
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

    // MARK: - 読み取り

    /// 登録済み全クラスタの `ClusterDescriptor` を返す。
    ///
    /// `clustersRoot` が存在しない場合は空配列を返す。
    /// cluster.json のデシリアライズに失敗したエントリはスキップする。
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

    /// 指定名のクラスタを返す。存在しなければ `nil`。
    public func get(name: String) throws -> ClusterDescriptor? {
        let jsonPath = "\(clustersRoot)/\(name)/cluster.json"
        guard FileManager.default.fileExists(atPath: jsonPath) else {
            return nil
        }
        return try loadDescriptor(at: jsonPath)
    }

    // MARK: - 書き込み

    /// 新規クラスタを永続化する。
    ///
    /// `cluster.json` が既に存在する場合は `ClusterRegistryError.alreadyExists` を throw する。
    public func add(_ descriptor: ClusterDescriptor) throws {
        let dir = "\(clustersRoot)/\(descriptor.name)"
        let jsonPath = "\(dir)/cluster.json"
        let fm = FileManager.default

        if fm.fileExists(atPath: jsonPath) {
            throw ClusterRegistryError.alreadyExists(descriptor.name)
        }

        // ディレクトリが未作成の場合は作成する
        if !fm.fileExists(atPath: dir) {
            do {
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            } catch {
                throw ClusterRegistryError.ioError(error)
            }
        }

        try writeDescriptor(descriptor, to: jsonPath)
    }

    /// クラスタメタデータを更新する(status 変更・subnet 上書き等)。
    ///
    /// `cluster.json` が存在しない場合は `ClusterRegistryError.notFound` を throw する。
    public func update(_ descriptor: ClusterDescriptor) throws {
        let jsonPath = "\(clustersRoot)/\(descriptor.name)/cluster.json"
        guard FileManager.default.fileExists(atPath: jsonPath) else {
            throw ClusterRegistryError.notFound(descriptor.name)
        }
        try writeDescriptor(descriptor, to: jsonPath)
    }

    /// クラスタを削除する。
    ///
    /// `cluster.json` のみを削除する。ディレクトリ削除は `ClusterLifecycle` が担当する。
    /// `cluster.json` が存在しない場合は `ClusterRegistryError.notFound` を throw する。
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

// MARK: - エラー型

/// `ClusterRegistry` が throw するエラー。
public enum ClusterRegistryError: Error {
    /// 同名の cluster.json が既に存在する。
    case alreadyExists(String)
    /// 指定名の cluster.json が存在しない。
    case notFound(String)
    /// ファイルシステム操作に失敗した。
    case ioError(Swift.Error)
}
