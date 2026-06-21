import Foundation
import Logging
import Yams

// MARK: - KubeconfigMerger

/// Performs a non-destructive merge of the admin kubeconfig into the user's kubeconfig.
public enum KubeconfigMerger {

    // MARK: - Errors

    enum Error: Swift.Error, CustomStringConvertible {
        case readFailure(path: String, underlying: Swift.Error)
        case parseFailure(path: String, underlying: Swift.Error)
        case serializeFailure(underlying: Swift.Error)
        case writeFailure(path: String, underlying: Swift.Error)
        case mkdirFailure(path: String, underlying: Swift.Error)
        case renameFailure(src: String, dst: String, underlying: Swift.Error)

        var description: String {
            switch self {
            case .readFailure(let path, let err):
                return "KubeconfigMerger: failed to read \(path): \(err)"
            case .parseFailure(let path, let err):
                return "KubeconfigMerger: failed to parse YAML at \(path): \(err)"
            case .serializeFailure(let err):
                return "KubeconfigMerger: failed to serialize YAML: \(err)"
            case .writeFailure(let path, let err):
                return "KubeconfigMerger: failed to write to \(path): \(err)"
            case .mkdirFailure(let path, let err):
                return "KubeconfigMerger: failed to create directory \(path): \(err)"
            case .renameFailure(let src, let dst, let err):
                return "KubeconfigMerger: failed to rename \(src) to \(dst): \(err)"
            }
        }
    }

    // MARK: - Public API

    /// Non-destructively merges the cluster/user/context entries from adminKubeconfigPath into userKubeconfigPath.
    ///
    /// - Existing entries with the same name are overwritten (idempotent on reinstall); all other entries are preserved.
    /// - current-context is never modified. If userKubeconfigPath is entirely new, it is left unset.
    /// - If userKubeconfigPath does not exist, it is created along with any missing parent directories.
    /// - Written with permission 0600 via atomic write (temp file + rename).
    ///
    /// - Parameters:
    ///   - adminKubeconfigPath: Path to the source admin kubeconfig.
    ///   - userKubeconfigPath:  Destination path (typically `~/.kube/config`).
    ///   - logger:              Logger.
    public static func mergeNonDestructive(
        adminKubeconfigPath: String,
        into userKubeconfigPath: String,
        logger: Logger
    ) throws {
        // --- 1. Parse the admin kubeconfig ---
        let adminYAML = try loadYAML(path: adminKubeconfigPath)

        let adminClusters = namedList(from: adminYAML, key: "clusters")
        let adminUsers    = namedList(from: adminYAML, key: "users")
        let adminContexts = namedList(from: adminYAML, key: "contexts")

        // --- 2. Load the user kubeconfig (empty skeleton if absent) ---
        var userYAML: [String: Any]
        let userExists = FileManager.default.fileExists(atPath: userKubeconfigPath)

        if userExists {
            userYAML = try loadYAML(path: userKubeconfigPath)
        } else {
            // Minimal kubeconfig skeleton (current-context is intentionally left unset)
            userYAML = [
                "apiVersion": "v1",
                "kind": "Config",
                "clusters": [[String: Any]](),
                "contexts": [[String: Any]](),
                "users": [[String: Any]](),
                "preferences": [String: Any](),
            ]
        }

        // --- 3. Merge each section (overwrite same-named entries, preserve all others) ---
        userYAML["clusters"] = mergeNamedList(
            base: namedList(from: userYAML, key: "clusters"),
            incoming: adminClusters
        )
        userYAML["users"] = mergeNamedList(
            base: namedList(from: userYAML, key: "users"),
            incoming: adminUsers
        )
        userYAML["contexts"] = mergeNamedList(
            base: namedList(from: userYAML, key: "contexts"),
            incoming: adminContexts
        )

        // Do not modify current-context:
        // - If userExists == true, keep the existing value as-is (even if the key is absent).
        // - If userExists == false (brand new file), leave it unset — no action needed.

        // --- 4. Serialize to YAML ---
        let outputYAML: String
        do {
            outputYAML = try Yams.dump(object: userYAML)
        } catch {
            throw Error.serializeFailure(underlying: error)
        }

        // --- 5. Create the output directory ---
        let outDir = (userKubeconfigPath as NSString).deletingLastPathComponent
        if !outDir.isEmpty {
            do {
                try FileManager.default.createDirectory(
                    atPath: outDir,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            } catch {
                throw Error.mkdirFailure(path: outDir, underlying: error)
            }
        }

        // --- 6. Atomic write: write to a temp file, then rename ---
        let tmpPath = userKubeconfigPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
        guard let data = outputYAML.data(using: .utf8) else {
            throw Error.writeFailure(path: tmpPath, underlying: CocoaError(.fileWriteUnknown))
        }

        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: .atomic)
        } catch {
            throw Error.writeFailure(path: tmpPath, underlying: error)
        }

        // Permission 0600
        guard chmod(tmpPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: tmpPath, underlying: err)
        }

        // Rename (atomic replacement)
        do {
            try FileManager.default.moveItem(atPath: tmpPath, toPath: userKubeconfigPath)
        } catch {
            do {
                _ = try FileManager.default.replaceItemAt(
                    URL(fileURLWithPath: userKubeconfigPath),
                    withItemAt: URL(fileURLWithPath: tmpPath),
                    backupItemName: nil,
                    options: []
                )
            } catch {
                throw Error.renameFailure(src: tmpPath, dst: userKubeconfigPath, underlying: error)
            }
        }

        // replaceItemAt may inherit the existing file's permissions, so re-apply 0600 after the swap.
        guard chmod(userKubeconfigPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: userKubeconfigPath, underlying: err)
        }

        logger.info(
            "KubeconfigMerger: merge complete",
            metadata: [
                "admin": "\(adminKubeconfigPath)",
                "dest":  "\(userKubeconfigPath)",
            ]
        )
    }

    // MARK: - Public API (remove)

    /// Removes the specified cluster / user / context entries from kubeconfigPath.
    ///
    /// - If an entry does not exist, it is silently ignored (idempotent).
    /// - If `current-context` matches contextName, it is set to the empty string `""`.
    /// - If the file does not exist, a log message is emitted and the function returns immediately (no-op).
    /// - Write uses the same atomic write + chmod 0600 approach as `mergeNonDestructive`.
    ///
    /// - Parameters:
    ///   - contextName:     Name of the context to remove.
    ///   - clusterName:     Name of the cluster to remove.
    ///   - userName:        Name of the user to remove.
    ///   - kubeconfigPath:  Path to the target kubeconfig (typically `~/.kube/config`).
    ///   - logger:          Logger.
    public static func removeCluster(
        contextName: String,
        clusterName: String,
        userName: String,
        from kubeconfigPath: String,
        logger: Logger
    ) throws {
        // --- 1. Check whether the file exists ---
        guard FileManager.default.fileExists(atPath: kubeconfigPath) else {
            logger.info(
                "KubeconfigMerger: file not found, skipping",
                metadata: ["path": "\(kubeconfigPath)"]
            )
            return
        }

        // --- 2. Load and parse ---
        var yaml = try loadYAML(path: kubeconfigPath)

        // --- 3. Remove the target entries from each section ---
        yaml["clusters"] = removeNamed(
            from: namedList(from: yaml, key: "clusters"),
            name: clusterName
        )
        yaml["users"] = removeNamed(
            from: namedList(from: yaml, key: "users"),
            name: userName
        )
        yaml["contexts"] = removeNamed(
            from: namedList(from: yaml, key: "contexts"),
            name: contextName
        )

        // --- 4. Clear current-context if it matches the removed context ---
        if let currentContext = yaml["current-context"] as? String,
           currentContext == contextName {
            yaml["current-context"] = ""
        }

        // --- 5. Serialize to YAML ---
        let outputYAML: String
        do {
            outputYAML = try Yams.dump(object: yaml)
        } catch {
            throw Error.serializeFailure(underlying: error)
        }

        // --- 6. Atomic write: write to a temp file, then rename ---
        let tmpPath = kubeconfigPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
        guard let data = outputYAML.data(using: .utf8) else {
            throw Error.writeFailure(path: tmpPath, underlying: CocoaError(.fileWriteUnknown))
        }

        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: .atomic)
        } catch {
            throw Error.writeFailure(path: tmpPath, underlying: error)
        }

        // Permission 0600
        guard chmod(tmpPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: tmpPath, underlying: err)
        }

        // Rename (atomic replacement)
        do {
            try FileManager.default.moveItem(atPath: tmpPath, toPath: kubeconfigPath)
        } catch {
            do {
                _ = try FileManager.default.replaceItemAt(
                    URL(fileURLWithPath: kubeconfigPath),
                    withItemAt: URL(fileURLWithPath: tmpPath),
                    backupItemName: nil,
                    options: []
                )
            } catch {
                throw Error.renameFailure(src: tmpPath, dst: kubeconfigPath, underlying: error)
            }
        }

        // replaceItemAt may inherit the existing file's permissions, so re-apply 0600 after the swap.
        guard chmod(kubeconfigPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: kubeconfigPath, underlying: err)
        }

        logger.info(
            "KubeconfigMerger: entry removal complete",
            metadata: [
                "context": "\(contextName)",
                "cluster": "\(clusterName)",
                "user":    "\(userName)",
                "path":    "\(kubeconfigPath)",
            ]
        )
    }

    // MARK: - Private Helpers

    /// Reads the file at `path` and returns it parsed as `[String: Any]` via Yams.
    private static func loadYAML(path: String) throws -> [String: Any] {
        let content: String
        do {
            content = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw Error.readFailure(path: path, underlying: error)
        }

        do {
            guard let parsed = try Yams.load(yaml: content) as? [String: Any] else {
                // Empty file or similar — treat as an empty dictionary.
                return [:]
            }
            return parsed
        } catch {
            throw Error.parseFailure(path: path, underlying: error)
        }
    }

    /// Extracts a named list (clusters / users / contexts) from a YAML object.
    /// Each element is a `[String: Any]`. Returns an empty array if the key is absent or malformed.
    private static func namedList(
        from yaml: [String: Any],
        key: String
    ) -> [[String: Any]] {
        guard let list = yaml[key] as? [[String: Any]] else { return [] }
        return list
    }

    /// Merges two named lists, overwriting same-named entries and preserving all others.
    ///
    /// - `base`:     Existing entries from the user kubeconfig.
    /// - `incoming`: Entries from the admin kubeconfig (replace base entries with the same name).
    /// - Returns:    Merged list preserving the original order of `base`, with new entries from `incoming` appended at the end.
    private static func mergeNamedList(
        base: [[String: Any]],
        incoming: [[String: Any]]
    ) -> [[String: Any]] {
        // Build a name → entry dictionary from the incoming entries.
        var incomingByName: [String: [String: Any]] = [:]
        for entry in incoming {
            if let name = entry["name"] as? String {
                incomingByName[name] = entry
            }
        }

        // Walk base and overwrite same-named entries with those from incoming.
        var result: [[String: Any]] = []
        var mergedNames: Set<String> = []

        for entry in base {
            if let name = entry["name"] as? String, let override = incomingByName[name] {
                result.append(override)
                mergedNames.insert(name)
            } else {
                result.append(entry)
                if let name = entry["name"] as? String {
                    mergedNames.insert(name)
                }
            }
        }

        // Append incoming entries that did not exist in base.
        for entry in incoming {
            if let name = entry["name"] as? String, !mergedNames.contains(name) {
                result.append(entry)
            }
        }

        return result
    }

    /// Returns the named list with the entry matching `name` removed.
    /// If no matching entry exists the original list is returned unchanged (idempotent).
    private static func removeNamed(
        from list: [[String: Any]],
        name: String
    ) -> [[String: Any]] {
        return list.filter { entry in
            guard let entryName = entry["name"] as? String else { return true }
            return entryName != name
        }
    }
}
