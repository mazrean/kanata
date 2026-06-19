import Foundation
import Logging
import Yams

// MARK: - KubeconfigMerger

/// admin kubeconfig を ユーザーの kubeconfig に非破壊マージする。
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
                return "KubeconfigMerger: \(path) の読み込みに失敗: \(err)"
            case .parseFailure(let path, let err):
                return "KubeconfigMerger: \(path) の YAML パースに失敗: \(err)"
            case .serializeFailure(let err):
                return "KubeconfigMerger: YAML シリアライズに失敗: \(err)"
            case .writeFailure(let path, let err):
                return "KubeconfigMerger: \(path) への書き込みに失敗: \(err)"
            case .mkdirFailure(let path, let err):
                return "KubeconfigMerger: ディレクトリ \(path) の作成に失敗: \(err)"
            case .renameFailure(let src, let dst, let err):
                return "KubeconfigMerger: \(src) → \(dst) のリネームに失敗: \(err)"
            }
        }
    }

    // MARK: - Public API

    /// adminKubeconfigPath の cluster/user/context を userKubeconfigPath に非破壊マージする。
    ///
    /// - 同名の既存エントリは上書き（再インストール冪等）、それ以外は温存。
    /// - current-context は変更しない。userKubeconfigPath が完全新規の場合も未設定のまま。
    /// - userKubeconfigPath が存在しない場合は新規作成。親ディレクトリも自動生成。
    /// - パーミッション 0600、atomic write（一時ファイル + rename）。
    ///
    /// - Parameters:
    ///   - adminKubeconfigPath: マージ元の admin kubeconfig パス。
    ///   - userKubeconfigPath:  マージ先（通常 `~/.kube/config`）。
    ///   - logger:              ロガー。
    public static func mergeNonDestructive(
        adminKubeconfigPath: String,
        into userKubeconfigPath: String,
        logger: Logger
    ) throws {
        // --- 1. admin kubeconfig をパース ---
        let adminYAML = try loadYAML(path: adminKubeconfigPath)

        let adminClusters = namedList(from: adminYAML, key: "clusters")
        let adminUsers    = namedList(from: adminYAML, key: "users")
        let adminContexts = namedList(from: adminYAML, key: "contexts")

        // --- 2. ユーザー kubeconfig を読み込む（無ければ空構造） ---
        var userYAML: [String: Any]
        let userExists = FileManager.default.fileExists(atPath: userKubeconfigPath)

        if userExists {
            userYAML = try loadYAML(path: userKubeconfigPath)
        } else {
            // 最小限の kubeconfig 骨格（current-context は設定しない）
            userYAML = [
                "apiVersion": "v1",
                "kind": "Config",
                "clusters": [[String: Any]](),
                "contexts": [[String: Any]](),
                "users": [[String: Any]](),
                "preferences": [String: Any](),
            ]
        }

        // --- 3. 各セクションをマージ（同名上書き、他温存） ---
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

        // current-context は変更しない:
        // - userExists == true なら既存値をそのまま（キーが無い場合も保持）
        // - userExists == false（完全新規）なら未設定のまま → 何もしない

        // --- 4. YAML シリアライズ ---
        let outputYAML: String
        do {
            outputYAML = try Yams.dump(object: userYAML)
        } catch {
            throw Error.serializeFailure(underlying: error)
        }

        // --- 5. 出力先ディレクトリを作成 ---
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

        // --- 6. アトミック書き込み: 一時ファイルに書いてリネーム ---
        let tmpPath = userKubeconfigPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
        guard let data = outputYAML.data(using: .utf8) else {
            throw Error.writeFailure(path: tmpPath, underlying: CocoaError(.fileWriteUnknown))
        }

        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: .atomic)
        } catch {
            throw Error.writeFailure(path: tmpPath, underlying: error)
        }

        // パーミッション 0600
        guard chmod(tmpPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: tmpPath, underlying: err)
        }

        // リネーム（アトミック置換）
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

        // replaceItemAt は既存ファイルのパーミッションを引き継ぐ場合があるため
        // 置換後も 0600 を保証する。
        guard chmod(userKubeconfigPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: userKubeconfigPath, underlying: err)
        }

        logger.info(
            "KubeconfigMerger: マージ完了",
            metadata: [
                "admin": "\(adminKubeconfigPath)",
                "dest":  "\(userKubeconfigPath)",
            ]
        )
    }

    // MARK: - Public API (remove)

    /// kubeconfigPath から指定の cluster / user / context エントリを除去する。
    ///
    /// - エントリが存在しない場合は何もしない（冪等）。
    /// - `current-context` が contextName と一致する場合は空文字列 `""` に設定する。
    /// - ファイルが存在しない場合はログを残して即返り（no-op）。
    /// - 書き込みは `mergeNonDestructive` と同じ atomic write + chmod 0600。
    ///
    /// - Parameters:
    ///   - contextName:     削除する context の名前。
    ///   - clusterName:     削除する cluster の名前。
    ///   - userName:        削除する user の名前。
    ///   - kubeconfigPath:  操作対象の kubeconfig パス（通常 `~/.kube/config`）。
    ///   - logger:          ロガー。
    public static func removeCluster(
        contextName: String,
        clusterName: String,
        userName: String,
        from kubeconfigPath: String,
        logger: Logger
    ) throws {
        // --- 1. ファイル不在チェック ---
        guard FileManager.default.fileExists(atPath: kubeconfigPath) else {
            logger.info(
                "KubeconfigMerger: ファイルが存在しないためスキップ",
                metadata: ["path": "\(kubeconfigPath)"]
            )
            return
        }

        // --- 2. 読み込み・パース ---
        var yaml = try loadYAML(path: kubeconfigPath)

        // --- 3. 各セクションから対象エントリを除去 ---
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

        // --- 4. current-context が削除対象なら空文字列に ---
        if let currentContext = yaml["current-context"] as? String,
           currentContext == contextName {
            yaml["current-context"] = ""
        }

        // --- 5. YAML シリアライズ ---
        let outputYAML: String
        do {
            outputYAML = try Yams.dump(object: yaml)
        } catch {
            throw Error.serializeFailure(underlying: error)
        }

        // --- 6. アトミック書き込み: 一時ファイルに書いてリネーム ---
        let tmpPath = kubeconfigPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
        guard let data = outputYAML.data(using: .utf8) else {
            throw Error.writeFailure(path: tmpPath, underlying: CocoaError(.fileWriteUnknown))
        }

        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: .atomic)
        } catch {
            throw Error.writeFailure(path: tmpPath, underlying: error)
        }

        // パーミッション 0600
        guard chmod(tmpPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: tmpPath, underlying: err)
        }

        // リネーム（アトミック置換）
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

        // replaceItemAt は既存ファイルのパーミッションを引き継ぐ場合があるため
        // 置換後も 0600 を保証する。
        guard chmod(kubeconfigPath, 0o600) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: kubeconfigPath, underlying: err)
        }

        logger.info(
            "KubeconfigMerger: エントリ削除完了",
            metadata: [
                "context": "\(contextName)",
                "cluster": "\(clusterName)",
                "user":    "\(userName)",
                "path":    "\(kubeconfigPath)",
            ]
        )
    }

    // MARK: - Private Helpers

    /// ファイルを読み込み、Yams でパースして `[String: Any]` として返す。
    private static func loadYAML(path: String) throws -> [String: Any] {
        let content: String
        do {
            content = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw Error.readFailure(path: path, underlying: error)
        }

        do {
            guard let parsed = try Yams.load(yaml: content) as? [String: Any] else {
                // 空ファイル等は空の辞書として扱う
                return [:]
            }
            return parsed
        } catch {
            throw Error.parseFailure(path: path, underlying: error)
        }
    }

    /// YAML オブジェクトから名前付きリスト（clusters / users / contexts）を取り出す。
    /// 各要素は `[String: Any]` 形式。取り出せなければ空配列を返す。
    private static func namedList(
        from yaml: [String: Any],
        key: String
    ) -> [[String: Any]] {
        guard let list = yaml[key] as? [[String: Any]] else { return [] }
        return list
    }

    /// 同名エントリ上書き・他温存で 2 つのリストをマージする。
    ///
    /// - `base`:     ユーザー kubeconfig の既存エントリ群。
    /// - `incoming`: admin kubeconfig のエントリ群（同名なら base を置換）。
    /// - Returns:    マージ済みリスト。元の base の順序を保ち、incoming の新規 entry を末尾追加。
    private static func mergeNamedList(
        base: [[String: Any]],
        incoming: [[String: Any]]
    ) -> [[String: Any]] {
        // incoming のエントリを name → entry の辞書にする
        var incomingByName: [String: [String: Any]] = [:]
        for entry in incoming {
            if let name = entry["name"] as? String {
                incomingByName[name] = entry
            }
        }

        // base を走査して同名エントリを incoming で上書き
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

        // base に存在しなかった incoming エントリを末尾追加
        for entry in incoming {
            if let name = entry["name"] as? String, !mergedNames.contains(name) {
                result.append(entry)
            }
        }

        return result
    }

    /// 名前付きリストから指定名のエントリを除去して返す。
    /// 対象が存在しない場合は元のリストをそのまま返す（冪等）。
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
