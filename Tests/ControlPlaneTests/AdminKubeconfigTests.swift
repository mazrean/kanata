// AdminKubeconfigTests — AdminKubeconfig unit tests
//
// Coverage:
//   - generate: output is a valid kubeconfig (has apiVersion/kind/clusters/users/contexts)
//   - server is fixed to https://127.0.0.1:6443 (policy Z: via host-side TCP proxy)
//   - ca/cert/key are embedded as base64 with no line breaks
//   - output file permission is 0600
//   - parent directory is created automatically
//
// Test framework: Swift Testing (import Testing, @Suite/@Test/#expect)
// Style: follows Tests/ControlPlaneTests/ControlPlaneStaticPodsTests.swift

import ControlPlane
import Foundation
import Logging
import Testing
import Yams

// MARK: - AdminKubeconfig tests

@Suite("AdminKubeconfig.generate")
struct AdminKubeconfigTests {
    private let logger = Logger(label: "test.adminkubeconfig")

    // Helper: generate test PKI into a temporary directory
    private func makePKIAndGenerate(
        apiserverIP: String = "192.168.210.2",
        clusterName: String = "kanata",
        contextName: String = "kanata",
        userName: String = "kanata-admin"
    ) throws -> (pkiDir: String, outPath: String) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("adminkube-\(UUID().uuidString)")
            .path
        let pkiDir = (base as NSString).appendingPathComponent("pki")
        let outPath = (base as NSString).appendingPathComponent("admin.kubeconfig")

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: "192.168.210.3",
            logger: logger
        )

        try AdminKubeconfig.generate(
            pkiDir: pkiDir,
            outPath: outPath,
            clusterName: clusterName,
            contextName: contextName,
            userName: userName,
            logger: logger
        )

        return (pkiDir, outPath)
    }

    @Test("generate: output file exists")
    func outputFileExists() throws {
        let (_, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        #expect(FileManager.default.fileExists(atPath: outPath), "admin.kubeconfig was not generated")
    }

    @Test("generate: output is a valid kubeconfig with apiVersion/kind")
    func validKubeconfigStructure() throws {
        let (_, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let kubeconfig = try #require(parsed, "admin.kubeconfig could not be parsed as YAML")

        #expect(kubeconfig["apiVersion"] as? String == "v1", "apiVersion is not v1")
        #expect(kubeconfig["kind"] as? String == "Config", "kind is not Config")
        #expect(kubeconfig["clusters"] is [[String: Any]], "clusters is missing")
        #expect(kubeconfig["users"] is [[String: Any]], "users is missing")
        #expect(kubeconfig["contexts"] is [[String: Any]], "contexts is missing")
    }

    @Test("generate: server is fixed to https://127.0.0.1:6443 (via host proxy)")
    func serverURLFormat() throws {
        // Policy Z: admin kubeconfig server is fixed to 127.0.0.1, pointing at the host-side TCP proxy.
        // Verify that 127.0.0.1:6443 is used regardless of the apiserverIP argument value.
        let apiserverIP = "192.168.210.2"
        let (_, outPath) = try makePKIAndGenerate(apiserverIP: apiserverIP)
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        #expect(
            content.contains("https://127.0.0.1:6443"),
            "server URL is not https://127.0.0.1:6443"
        )
        #expect(
            !content.contains("https://\(apiserverIP):6443"),
            "server URL leaks apiserverIP (must be fixed to 127.0.0.1)"
        )
    }

    @Test("generate: ca/cert/key are embedded as base64 with no line breaks")
    func base64DataFields() throws {
        let (pkiDir, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let kubeconfig = try #require(parsed)

        // clusters[0].cluster.certificate-authority-data
        let clusters = try #require(kubeconfig["clusters"] as? [[String: Any]])
        let cluster0 = try #require(clusters.first)
        let clusterDetail = try #require(cluster0["cluster"] as? [String: Any])
        let caData = try #require(clusterDetail["certificate-authority-data"] as? String, "certificate-authority-data is missing")
        #expect(!caData.isEmpty, "certificate-authority-data is empty")
        #expect(!caData.contains("\n"), "certificate-authority-data contains a newline (violates no-line-break base64 requirement)")

        // Encode the actual ca.crt as base64 and verify it matches
        let caCrtPath = (pkiDir as NSString).appendingPathComponent("ca.crt")
        let caCrtData = try Data(contentsOf: URL(fileURLWithPath: caCrtPath))
        let expectedCA = caCrtData.base64EncodedString(options: [])
        #expect(caData == expectedCA, "certificate-authority-data does not match the base64 of ca.crt")

        // users[0].user
        let users = try #require(kubeconfig["users"] as? [[String: Any]])
        let user0 = try #require(users.first)
        let userDetail = try #require(user0["user"] as? [String: Any])

        let certData = try #require(userDetail["client-certificate-data"] as? String, "client-certificate-data is missing")
        #expect(!certData.isEmpty, "client-certificate-data is empty")
        #expect(!certData.contains("\n"), "client-certificate-data contains a newline")

        let keyData = try #require(userDetail["client-key-data"] as? String, "client-key-data is missing")
        #expect(!keyData.isEmpty, "client-key-data is empty")
        #expect(!keyData.contains("\n"), "client-key-data contains a newline")
    }

    @Test("generate: cluster/context/user names match the arguments")
    func namesMatchArguments() throws {
        let clusterName = "kanata"
        let contextName = "kanata"
        let userName = "kanata-admin"

        let (_, outPath) = try makePKIAndGenerate(
            clusterName: clusterName,
            contextName: contextName,
            userName: userName
        )
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let kubeconfig = try #require(parsed)

        let clusters = try #require(kubeconfig["clusters"] as? [[String: Any]])
        #expect(clusters.first?["name"] as? String == clusterName, "clusters[0].name is not \(clusterName)")

        let users = try #require(kubeconfig["users"] as? [[String: Any]])
        #expect(users.first?["name"] as? String == userName, "users[0].name is not \(userName)")

        let contexts = try #require(kubeconfig["contexts"] as? [[String: Any]])
        #expect(contexts.first?["name"] as? String == contextName, "contexts[0].name is not \(contextName)")

        #expect(kubeconfig["current-context"] as? String == contextName, "current-context is not \(contextName)")
    }

    @Test("generate: output file permission is 0600")
    func outputPermission() throws {
        let (_, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let attrs = try FileManager.default.attributesOfItem(atPath: outPath)
        let perm = attrs[.posixPermissions] as? Int
        #expect(perm == 0o600, "admin.kubeconfig permission is not 0600: \(String(format: "%04o", perm ?? 0))")
    }

    @Test("generate: parent directory is created automatically")
    func parentDirAutoCreated() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("adminkube-dir-\(UUID().uuidString)")
            .path
        let pkiDir = (base as NSString).appendingPathComponent("pki")
        // outPath parent (nested/sub) is not created in advance
        let outPath = (base as NSString)
            .appendingPathComponent("nested/sub/admin.kubeconfig")
        defer { try? FileManager.default.removeItem(atPath: base) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        #expect(throws: Never.self) {
            try AdminKubeconfig.generate(
                pkiDir: pkiDir,
                outPath: outPath,
                clusterName: "kanata",
                contextName: "kanata",
                userName: "kanata-admin",
                logger: logger
            )
        }
        #expect(FileManager.default.fileExists(atPath: outPath), "outPath was not generated")
    }
}

// MARK: - generateComponentKubeconfig tests

@Suite("AdminKubeconfig.generateComponentKubeconfig")
struct AdminKubeconfigComponentTests {
    private let logger = Logger(label: "test.componentkubeconfig")

    private func makePKIAndGenerateComponent(
        apiserverIP: String = "192.168.210.2",
        certName: String = "controller-manager",
        userName: String = "system:kube-controller-manager"
    ) throws -> (pkiDir: String, outPath: String) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("compkube-\(UUID().uuidString)")
            .path
        let pkiDir = (base as NSString).appendingPathComponent("pki")
        let outPath = (pkiDir as NSString).appendingPathComponent("\(certName).conf")

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: "192.168.210.3",
            logger: logger
        )

        try AdminKubeconfig.generateComponentKubeconfig(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            outPath: outPath,
            clusterName: "kanata",
            contextName: userName,
            userName: userName,
            certName: certName,
            logger: logger
        )

        return (pkiDir, outPath)
    }

    @Test("generateComponentKubeconfig: controller-manager.conf is generated")
    func controllerManagerConfExists() throws {
        let (base, outPath) = try makePKIAndGenerateComponent(
            certName: "controller-manager",
            userName: "system:kube-controller-manager"
        )
        defer { try? FileManager.default.removeItem(atPath: (base as NSString).deletingLastPathComponent) }

        #expect(FileManager.default.fileExists(atPath: outPath), "controller-manager.conf was not generated")
    }

    @Test("generateComponentKubeconfig: scheduler.conf is generated")
    func schedulerConfExists() throws {
        let (base, outPath) = try makePKIAndGenerateComponent(
            certName: "scheduler",
            userName: "system:kube-scheduler"
        )
        defer { try? FileManager.default.removeItem(atPath: (base as NSString).deletingLastPathComponent) }

        #expect(FileManager.default.fileExists(atPath: outPath), "scheduler.conf was not generated")
    }

    @Test("generateComponentKubeconfig: server uses the actual apiserverIP (not 127.0.0.1)")
    func serverURLIsApiserverIP() throws {
        let apiserverIP = "192.168.210.2"
        let (base, outPath) = try makePKIAndGenerateComponent(apiserverIP: apiserverIP)
        defer { try? FileManager.default.removeItem(atPath: (base as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        #expect(
            content.contains("https://\(apiserverIP):6443"),
            "server URL is not https://\(apiserverIP):6443"
        )
        #expect(
            !content.contains("https://127.0.0.1:6443"),
            "server URL is 127.0.0.1 (cm/scheduler require the actual IP)"
        )
    }

    @Test("generateComponentKubeconfig: user name is system:kube-controller-manager")
    func controllerManagerUserName() throws {
        let userName = "system:kube-controller-manager"
        let (base, outPath) = try makePKIAndGenerateComponent(
            certName: "controller-manager",
            userName: userName
        )
        defer { try? FileManager.default.removeItem(atPath: (base as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let kubeconfig = try #require(parsed)

        let users = try #require(kubeconfig["users"] as? [[String: Any]])
        #expect(users.first?["name"] as? String == userName, "users[0].name is not \(userName)")
        #expect(kubeconfig["current-context"] as? String == userName, "current-context is not \(userName)")
    }

    @Test("generateComponentKubeconfig: user name is system:kube-scheduler")
    func schedulerUserName() throws {
        let userName = "system:kube-scheduler"
        let (base, outPath) = try makePKIAndGenerateComponent(
            certName: "scheduler",
            userName: userName
        )
        defer { try? FileManager.default.removeItem(atPath: (base as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let kubeconfig = try #require(parsed)

        let users = try #require(kubeconfig["users"] as? [[String: Any]])
        #expect(users.first?["name"] as? String == userName, "users[0].name is not \(userName)")
        #expect(kubeconfig["current-context"] as? String == userName, "current-context is not \(userName)")
    }

    @Test("generateComponentKubeconfig: output file permission is 0600")
    func outputPermission() throws {
        let (base, outPath) = try makePKIAndGenerateComponent()
        defer { try? FileManager.default.removeItem(atPath: (base as NSString).deletingLastPathComponent) }

        let attrs = try FileManager.default.attributesOfItem(atPath: outPath)
        let perm = attrs[.posixPermissions] as? Int
        #expect(perm == 0o600, "controller-manager.conf permission is not 0600: \(String(format: "%04o", perm ?? 0))")
    }

    @Test("generateComponentKubeconfig: skips when file already exists (idempotent)")
    func idempotent() throws {
        let apiserverIP = "192.168.210.2"
        let (base, outPath) = try makePKIAndGenerateComponent(apiserverIP: apiserverIP)
        defer { try? FileManager.default.removeItem(atPath: (base as NSString).deletingLastPathComponent) }

        // Second call must not throw
        #expect(throws: Never.self) {
            try AdminKubeconfig.generateComponentKubeconfig(
                pkiDir: base,
                apiserverIP: apiserverIP,
                outPath: outPath,
                clusterName: "kanata",
                contextName: "system:kube-controller-manager",
                userName: "system:kube-controller-manager",
                certName: "controller-manager",
                logger: logger
            )
        }
        // Content must be unchanged
        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        #expect(content.contains("https://\(apiserverIP):6443"), "server URL is incorrect after idempotent call")
    }
}
