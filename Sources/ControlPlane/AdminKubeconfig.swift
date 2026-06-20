import Foundation
import Logging
import Yams

// MARK: - AdminKubeconfig

/// PKI ディレクトリの証明書から admin kubeconfig を生成する。
public enum AdminKubeconfig {

    // MARK: - Errors

    enum Error: Swift.Error, CustomStringConvertible {
        case fileReadFailure(path: String, underlying: Swift.Error)
        case writeFailure(path: String, underlying: Swift.Error)
        case mkdirFailure(path: String, underlying: Swift.Error)
        case renameFailure(src: String, dst: String, underlying: Swift.Error)

        var description: String {
            switch self {
            case .fileReadFailure(let path, let err):
                return "AdminKubeconfig: \(path) の読み込みに失敗: \(err)"
            case .writeFailure(let path, let err):
                return "AdminKubeconfig: \(path) への書き込みに失敗: \(err)"
            case .mkdirFailure(let path, let err):
                return "AdminKubeconfig: ディレクトリ \(path) の作成に失敗: \(err)"
            case .renameFailure(let src, let dst, let err):
                return "AdminKubeconfig: \(src) → \(dst) のリネームに失敗: \(err)"
            }
        }
    }

    // MARK: - Public API

    /// PKI ディレクトリの ca.crt / admin.crt / admin.key を読み込み、
    /// base64 埋め込み済みの kubeconfig を outPath にアトミックに書き出す。
    ///
    /// - Parameters:
    ///   - pkiDir:       PKI ファイルが格納されているディレクトリパス。
    ///   - apiserverIP:  API サーバーの IP アドレス（`https://<apiserverIP>:6443` に展開）。
    ///   - outPath:      出力先 kubeconfig ファイルパス。親ディレクトリは自動生成。
    ///   - clusterName:  clusters[].name（通常 "kanata"）。
    ///   - contextName:  contexts[].name および current-context（通常 "kanata"）。
    ///   - userName:     users[].name および contexts[].context.user（通常 "kanata-admin"）。
    ///   - logger:       ロガー。
    /// - Returns: outPath（ `@discardableResult`）。
    @discardableResult
    public static func generate(
        pkiDir: String,
        apiserverIP: String,
        outPath: String,
        clusterName: String,
        contextName: String,
        userName: String,
        logger: Logger
    ) throws -> String {
        // 証明書ファイルを base64（改行なし）エンコード
        let caCrtPath      = (pkiDir as NSString).appendingPathComponent("ca.crt")
        let adminCrtPath   = (pkiDir as NSString).appendingPathComponent("admin.crt")
        let adminKeyPath   = (pkiDir as NSString).appendingPathComponent("admin.key")

        let caCrtB64      = try base64Contents(of: caCrtPath)
        let adminCrtB64   = try base64Contents(of: adminCrtPath)
        let adminKeyB64   = try base64Contents(of: adminKeyPath)

        // admin kubeconfig は常に host-side proxy 経由でアクセスする(方針 Z)。
        // apiserver cert の SAN に 127.0.0.1 が既に含まれている(PKIBootstrapper.swift:66)。
        _ = apiserverIP  // フロー整合のため引数は残す(PKI 生成側で使用)
        let server = "https://127.0.0.1:6443"

        // cp-bootstrap.sh の gen_kubeconfig と同じ構造の YAML を構築
        let yaml = """
            apiVersion: v1
            kind: Config
            clusters:
            - cluster:
                certificate-authority-data: \(caCrtB64)
                server: \(server)
              name: \(clusterName)
            contexts:
            - context:
                cluster: \(clusterName)
                user: \(userName)
              name: \(contextName)
            current-context: \(contextName)
            users:
            - name: \(userName)
              user:
                client-certificate-data: \(adminCrtB64)
                client-key-data: \(adminKeyB64)
            """

        // 出力先ディレクトリを作成
        let outDir = (outPath as NSString).deletingLastPathComponent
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

        // アトミック書き込み: 一時ファイルに書いてリネーム
        let tmpPath = outPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
        guard let data = yaml.data(using: .utf8) else {
            throw Error.writeFailure(path: tmpPath, underlying: CocoaError(.fileWriteUnknown))
        }

        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: .atomic)
        } catch {
            throw Error.writeFailure(path: tmpPath, underlying: error)
        }

        // パーミッション 0600 を設定
        try setPermission(path: tmpPath, mode: 0o600)

        // リネーム（アトミック置換）
        do {
            try FileManager.default.moveItem(atPath: tmpPath, toPath: outPath)
        } catch {
            // 既存ファイルがある場合は上書きリネーム
            do {
                _ = try FileManager.default.replaceItemAt(
                    URL(fileURLWithPath: outPath),
                    withItemAt: URL(fileURLWithPath: tmpPath),
                    backupItemName: nil,
                    options: []
                )
            } catch {
                throw Error.renameFailure(src: tmpPath, dst: outPath, underlying: error)
            }
        }

        logger.info("AdminKubeconfig: 生成完了", metadata: ["path": "\(outPath)"])
        return outPath
    }

    /// PKI ディレクトリの証明書から control-plane コンポーネント用 kubeconfig を生成する。
    ///
    /// admin kubeconfig と異なり、`server` は `apiserverIP` の実 IP を使う。
    /// cm/scheduler は各自の VM 内で動くため、host-side proxy を経由しない。
    ///
    /// - Parameters:
    ///   - pkiDir:       PKI ファイルが格納されているディレクトリパス。
    ///   - apiserverIP:  API サーバーの実 IP アドレス（`https://<apiserverIP>:6443` に展開）。
    ///   - outPath:      出力先 kubeconfig ファイルパス（例: pkiDir/controller-manager.conf）。
    ///   - clusterName:  clusters[].name。
    ///   - contextName:  contexts[].name および current-context。
    ///   - userName:     users[].name および contexts[].context.user。
    ///   - certName:     クライアント証明書のベース名（例: "controller-manager"）。
    ///   - logger:       ロガー。
    /// - Returns: outPath（`@discardableResult`）。
    @discardableResult
    public static func generateComponentKubeconfig(
        pkiDir: String,
        apiserverIP: String,
        outPath: String,
        clusterName: String,
        contextName: String,
        userName: String,
        certName: String,
        logger: Logger
    ) throws -> String {
        // 既存の .conf はスキップ(冪等)
        if FileManager.default.fileExists(atPath: outPath) {
            logger.info("AdminKubeconfig: 既存ファイルをスキップ", metadata: ["path": "\(outPath)"])
            return outPath
        }

        let caCrtPath  = (pkiDir as NSString).appendingPathComponent("ca.crt")
        let certPath   = (pkiDir as NSString).appendingPathComponent("\(certName).crt")
        let keyPath    = (pkiDir as NSString).appendingPathComponent("\(certName).key")

        let caCrtB64  = try base64Contents(of: caCrtPath)
        let certB64   = try base64Contents(of: certPath)
        let keyB64    = try base64Contents(of: keyPath)

        // cm/scheduler は VM 内で直接 apiserver に繋ぐため実 IP を使う
        let server = "https://\(apiserverIP):6443"

        let yaml = """
            apiVersion: v1
            kind: Config
            clusters:
            - cluster:
                certificate-authority-data: \(caCrtB64)
                server: \(server)
              name: \(clusterName)
            contexts:
            - context:
                cluster: \(clusterName)
                user: \(userName)
              name: \(contextName)
            current-context: \(contextName)
            users:
            - name: \(userName)
              user:
                client-certificate-data: \(certB64)
                client-key-data: \(keyB64)
            """

        // 出力先ディレクトリを作成
        let outDir = (outPath as NSString).deletingLastPathComponent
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

        // アトミック書き込み: 一時ファイルに書いてリネーム
        let tmpPath = outPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
        guard let data = yaml.data(using: .utf8) else {
            throw Error.writeFailure(path: tmpPath, underlying: CocoaError(.fileWriteUnknown))
        }

        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: .atomic)
        } catch {
            throw Error.writeFailure(path: tmpPath, underlying: error)
        }

        try setPermission(path: tmpPath, mode: 0o600)

        do {
            try FileManager.default.moveItem(atPath: tmpPath, toPath: outPath)
        } catch {
            do {
                _ = try FileManager.default.replaceItemAt(
                    URL(fileURLWithPath: outPath),
                    withItemAt: URL(fileURLWithPath: tmpPath),
                    backupItemName: nil,
                    options: []
                )
            } catch {
                throw Error.renameFailure(src: tmpPath, dst: outPath, underlying: error)
            }
        }

        logger.info("AdminKubeconfig: コンポーネント kubeconfig 生成完了", metadata: ["path": "\(outPath)"])
        return outPath
    }

    // MARK: - Private Helpers

    /// ファイルを読み込み、base64 改行なし文字列として返す。
    private static func base64Contents(of path: String) throws -> String {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return data.base64EncodedString(options: [])
        } catch {
            throw Error.fileReadFailure(path: path, underlying: error)
        }
    }

    /// ファイルのパーミッションを設定する。
    private static func setPermission(path: String, mode: mode_t) throws {
        guard chmod(path, mode) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: path, underlying: err)
        }
    }
}
