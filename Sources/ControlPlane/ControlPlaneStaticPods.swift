import Foundation
import Logging

// MARK: - ControlPlaneStaticPods

/// Expands embedded templates and writes static pod manifests to destDir.
public struct ControlPlaneStaticPods {
    public struct Parameters {
        public var apiserverIP: String
        public var etcdIP: String
        public var pkiDir: String
        public var k8sVersion: String
        public var etcdVersion: String
        /// Absolute host path for the etcd data directory. Must persist across reboots.
        /// Wired to <stateDir>/storage/etcd-data by the caller (KanataCommand).
        public var etcdDataDir: String
        public var coreDNSIP: String
        public var coreDNSConfigDir: String
        public var coreDNSVersion: String

        public init(
            apiserverIP: String,
            etcdIP: String,
            pkiDir: String,
            k8sVersion: String,
            etcdVersion: String,
            etcdDataDir: String,
            coreDNSIP: String,
            coreDNSConfigDir: String,
            coreDNSVersion: String
        ) {
            self.apiserverIP = apiserverIP
            self.etcdIP = etcdIP
            self.pkiDir = pkiDir
            self.k8sVersion = k8sVersion
            self.etcdVersion = etcdVersion
            self.etcdDataDir = etcdDataDir
            self.coreDNSIP = coreDNSIP
            self.coreDNSConfigDir = coreDNSConfigDir
            self.coreDNSVersion = coreDNSVersion
        }
    }

    /// Thrown when a template cannot be found or a write fails.
    public struct CPManifestError: Error, CustomStringConvertible {
        public let description: String
    }

    // MARK: - Public API

    /// Pure function that substitutes {{TOKEN}} placeholders in a template string.
    /// Bundle-independent so tests can call it directly.
    public static func render(template: String, parameters: Parameters) -> String {
        template
            .replacingOccurrences(of: "{{CP_APISERVER_IP}}", with: parameters.apiserverIP)
            .replacingOccurrences(of: "{{CP_ETCD_IP}}", with: parameters.etcdIP)
            .replacingOccurrences(of: "{{PKI_DIR}}", with: parameters.pkiDir)
            .replacingOccurrences(of: "{{K8S_VERSION}}", with: parameters.k8sVersion)
            .replacingOccurrences(of: "{{ETCD_VERSION}}", with: parameters.etcdVersion)
            .replacingOccurrences(of: "{{ETCD_DATA_DIR}}", with: parameters.etcdDataDir)
            .replacingOccurrences(of: "{{CP_DNS_IP}}", with: parameters.coreDNSIP)
            .replacingOccurrences(of: "{{COREDNS_CONFIG_DIR}}", with: parameters.coreDNSConfigDir)
            .replacingOccurrences(of: "{{COREDNS_VERSION}}", with: parameters.coreDNSVersion)
    }

    /// Reads embedded templates from Bundle.module (control-plane/*.yaml),
    /// substitutes {{TOKEN}} placeholders with `parameters`, and writes *.yaml files to destDir.
    /// Returns an array of written file paths. Throws if a template is missing or a write fails.
    public static func materialize(
        into destDir: String,
        parameters: Parameters,
        logger: Logger
    ) throws -> [String] {
        // Resolve the control-plane directory from the bundle.
        guard let bundleDir = Bundle.module.url(forResource: "control-plane", withExtension: nil) else {
            throw CPManifestError(
                description: "control-plane directory not found in Bundle.module. Check the resources configuration in Package.swift."
            )
        }

        // Create destDir if it does not exist.
        let fm = FileManager.default
        try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)

        let templateNames = ["etcd", "kube-apiserver", "kube-controller-manager", "kube-scheduler", "coredns"]
        var written: [String] = []

        for name in templateNames {
            let templateURL = bundleDir.appendingPathComponent("\(name).yaml")

            // Load the template
            guard let rawContent = try? String(contentsOf: templateURL, encoding: .utf8) else {
                throw CPManifestError(
                    description: "template not found: \(templateURL.path)"
                )
            }

            // Substitute placeholders
            let rendered = render(template: rawContent, parameters: parameters)

            // Write the rendered file
            let destPath = (destDir as NSString).appendingPathComponent("\(name).yaml")
            guard let data = rendered.data(using: .utf8) else {
                throw CPManifestError(description: "UTF-8 encoding failed: \(name).yaml")
            }
            try data.write(to: URL(fileURLWithPath: destPath), options: .atomic)

            written.append(destPath)
        }

        logger.info(
            "ControlPlaneStaticPods: wrote \(written.count) file(s)",
            metadata: ["destDir": "\(destDir)"]
        )

        return written
    }
}
