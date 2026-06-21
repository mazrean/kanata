import Foundation
import Logging
import Yams

// MARK: - AdminKubeconfig

/// Generates an admin kubeconfig from certificates in the PKI directory.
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
                return "AdminKubeconfig: failed to read \(path): \(err)"
            case .writeFailure(let path, let err):
                return "AdminKubeconfig: failed to write to \(path): \(err)"
            case .mkdirFailure(let path, let err):
                return "AdminKubeconfig: failed to create directory \(path): \(err)"
            case .renameFailure(let src, let dst, let err):
                return "AdminKubeconfig: failed to rename \(src) to \(dst): \(err)"
            }
        }
    }

    // MARK: - Public API

    /// Reads ca.crt / admin.crt / admin.key from the PKI directory and atomically writes
    /// a kubeconfig with base64-embedded certificates to outPath.
    ///
    /// - Parameters:
    ///   - pkiDir:       Path to the directory containing the PKI files.
    ///   - outPath:      Destination kubeconfig file path. Parent directories are created automatically.
    ///   - clusterName:  clusters[].name (typically "kanata").
    ///   - contextName:  contexts[].name and current-context (typically "kanata").
    ///   - userName:     users[].name and contexts[].context.user (typically "kanata-admin").
    ///   - logger:       Logger.
    /// - Returns: outPath (`@discardableResult`).
    @discardableResult
    public static func generate(
        pkiDir: String,
        outPath: String,
        clusterName: String,
        contextName: String,
        userName: String,
        serverPort: Int = 6443,
        logger: Logger
    ) throws -> String {
        // Base64-encode the certificate files (no line breaks)
        let caCrtPath      = (pkiDir as NSString).appendingPathComponent("ca.crt")
        let adminCrtPath   = (pkiDir as NSString).appendingPathComponent("admin.crt")
        let adminKeyPath   = (pkiDir as NSString).appendingPathComponent("admin.key")

        let caCrtB64      = try base64Contents(of: caCrtPath)
        let adminCrtB64   = try base64Contents(of: adminCrtPath)
        let adminKeyB64   = try base64Contents(of: adminKeyPath)

        // The admin kubeconfig always connects through the host-side proxy (policy Z).
        // 127.0.0.1 is already included in the apiserver cert's SAN (PKIBootstrapper.swift:66).
        // serverPort is the per-cluster APIServerProxy bind port (for multi-cluster coexistence).
        let server = "https://127.0.0.1:\(serverPort)"

        // Build a YAML structure matching gen_kubeconfig in cp-bootstrap.sh.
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

        // Create the output directory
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

        // Atomic write: write to a temp file, then rename
        let tmpPath = outPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
        guard let data = yaml.data(using: .utf8) else {
            throw Error.writeFailure(path: tmpPath, underlying: CocoaError(.fileWriteUnknown))
        }

        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: .atomic)
        } catch {
            throw Error.writeFailure(path: tmpPath, underlying: error)
        }

        // Set permission 0600
        try setPermission(path: tmpPath, mode: 0o600)

        // Rename (atomic replacement)
        do {
            try FileManager.default.moveItem(atPath: tmpPath, toPath: outPath)
        } catch {
            // If the destination already exists, overwrite it.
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

        logger.info("AdminKubeconfig: generation complete", metadata: ["path": "\(outPath)"])
        return outPath
    }

    /// Generates a kubeconfig for control-plane components from certificates in the PKI directory.
    ///
    /// Unlike the admin kubeconfig, `server` uses the real IP of `apiserverIP`.
    /// controller-manager/scheduler run inside their own VMs and do not go through the host-side proxy.
    ///
    /// - Parameters:
    ///   - pkiDir:       Path to the directory containing the PKI files.
    ///   - apiserverIP:  Real IP address of the API server (expanded to `https://<apiserverIP>:6443`).
    ///   - outPath:      Destination kubeconfig file path (e.g. pkiDir/controller-manager.conf).
    ///   - clusterName:  clusters[].name.
    ///   - contextName:  contexts[].name and current-context.
    ///   - userName:     users[].name and contexts[].context.user.
    ///   - certName:     Base name of the client certificate (e.g. "controller-manager").
    ///   - logger:       Logger.
    /// - Returns: outPath (`@discardableResult`).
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
        // Skip if the .conf already exists (idempotent)
        if FileManager.default.fileExists(atPath: outPath) {
            logger.info("AdminKubeconfig: existing file found, skipping", metadata: ["path": "\(outPath)"])
            return outPath
        }

        let caCrtPath  = (pkiDir as NSString).appendingPathComponent("ca.crt")
        let certPath   = (pkiDir as NSString).appendingPathComponent("\(certName).crt")
        let keyPath    = (pkiDir as NSString).appendingPathComponent("\(certName).key")

        let caCrtB64  = try base64Contents(of: caCrtPath)
        let certB64   = try base64Contents(of: certPath)
        let keyB64    = try base64Contents(of: keyPath)

        // controller-manager/scheduler connect directly to apiserver inside the VM, so use the real IP.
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

        // Create the output directory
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

        // Atomic write: write to a temp file, then rename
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

        logger.info("AdminKubeconfig: component kubeconfig generation complete", metadata: ["path": "\(outPath)"])
        return outPath
    }

    // MARK: - Private Helpers

    /// Reads the file at `path` and returns its contents as a base64-encoded string (no line breaks).
    private static func base64Contents(of path: String) throws -> String {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return data.base64EncodedString(options: [])
        } catch {
            throw Error.fileReadFailure(path: path, underlying: error)
        }
    }

    /// Sets the POSIX permission bits on the file at `path`.
    private static func setPermission(path: String, mode: mode_t) throws {
        guard chmod(path, mode) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            throw Error.writeFailure(path: path, underlying: err)
        }
    }
}
