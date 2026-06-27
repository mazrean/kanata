// ControlPlaneStaticPodsTests — ControlPlaneStaticPods unit and integration tests
//
// Coverage:
//   - render(template:parameters:): all 8 token substitutions and detection of residual "{{"
//   - materialize(into:parameters:logger:): generation of 5 files and content verification
//   - parseability of generated YAML via StaticPodManifestParser.parse (embedded manifest validity regression)
//
// Test framework: Swift Testing (import Testing, @Suite/@Test/#expect)
// Style: follows Tests/StaticPodSourceTests/StaticPodSourceTests.swift

import ControlPlane
import Foundation
import Logging
import StaticPodSource
import Testing

// MARK: - render(template:parameters:) tests

@Suite("ControlPlaneStaticPods.render")
struct RenderTests {

    private let params = ControlPlaneStaticPods.Parameters(
        apiserverIP: "10.0.0.2",
        etcdIP: "10.0.0.3",
        pkiDir: "/etc/kubernetes/pki",
        k8sVersion: "v1.36.0",
        etcdVersion: "3.5.16-0",
        etcdDataDir: "/var/lib/kanata/storage/etcd-data",
        coreDNSIP: "10.0.0.4",
        coreDNSConfigDir: "/tmp/coredns",
        coreDNSVersion: "1.12.1"
    )

    @Test("All 9 tokens are replaced and \"{{\" does not remain in the output")
    func allTokensReplaced() {
        let template = """
            apiserver: {{CP_APISERVER_IP}}
            etcd: {{CP_ETCD_IP}}
            pki: {{PKI_DIR}}
            k8s: {{K8S_VERSION}}
            etcd-ver: {{ETCD_VERSION}}
            etcd-data: {{ETCD_DATA_DIR}}
            dns-ip: {{CP_DNS_IP}}
            dns-dir: {{COREDNS_CONFIG_DIR}}
            dns-ver: {{COREDNS_VERSION}}
            """
        let result = ControlPlaneStaticPods.render(template: template, parameters: params)
        #expect(!result.contains("{{"))
        #expect(result.contains("10.0.0.2"), "CP_APISERVER_IP was not substituted")
        #expect(result.contains("10.0.0.3"), "CP_ETCD_IP was not substituted")
        #expect(result.contains("/etc/kubernetes/pki"), "PKI_DIR was not substituted")
        #expect(result.contains("v1.36.0"), "K8S_VERSION was not substituted")
        #expect(result.contains("3.5.16-0"), "ETCD_VERSION was not substituted")
        #expect(result.contains("/var/lib/kanata/storage/etcd-data"), "ETCD_DATA_DIR was not substituted")
        #expect(result.contains("10.0.0.4"), "CP_DNS_IP was not substituted")
        #expect(result.contains("/tmp/coredns"), "COREDNS_CONFIG_DIR was not substituted")
        #expect(result.contains("1.12.1"), "COREDNS_VERSION was not substituted")
    }

    @Test("{{ETCD_DATA_DIR}} is replaced with etcdDataDir")
    func etcdDataDirToken() {
        let result = ControlPlaneStaticPods.render(
            template: "path={{ETCD_DATA_DIR}}",
            parameters: params
        )
        #expect(result == "path=/var/lib/kanata/storage/etcd-data")
    }

    @Test("{{CP_APISERVER_IP}} is replaced with apiserverIP")
    func apiserverIPToken() {
        let result = ControlPlaneStaticPods.render(
            template: "addr={{CP_APISERVER_IP}}",
            parameters: params
        )
        #expect(result == "addr=10.0.0.2")
    }

    @Test("{{CP_ETCD_IP}} is replaced with etcdIP")
    func etcdIPToken() {
        let result = ControlPlaneStaticPods.render(
            template: "addr={{CP_ETCD_IP}}",
            parameters: params
        )
        #expect(result == "addr=10.0.0.3")
    }

    @Test("{{PKI_DIR}} is replaced with pkiDir")
    func pkiDirToken() {
        let result = ControlPlaneStaticPods.render(
            template: "path={{PKI_DIR}}",
            parameters: params
        )
        #expect(result == "path=/etc/kubernetes/pki")
    }

    @Test("{{K8S_VERSION}} is replaced with k8sVersion")
    func k8sVersionToken() {
        let result = ControlPlaneStaticPods.render(
            template: "image=registry.k8s.io/kube-apiserver:{{K8S_VERSION}}",
            parameters: params
        )
        #expect(result == "image=registry.k8s.io/kube-apiserver:v1.36.0")
    }

    @Test("{{ETCD_VERSION}} is replaced with etcdVersion")
    func etcdVersionToken() {
        let result = ControlPlaneStaticPods.render(
            template: "image=registry.k8s.io/etcd:{{ETCD_VERSION}}",
            parameters: params
        )
        #expect(result == "image=registry.k8s.io/etcd:3.5.16-0")
    }

    @Test("A template containing no tokens is returned as-is")
    func noTokensPassthrough() {
        let template = "no tokens here"
        let result = ControlPlaneStaticPods.render(template: template, parameters: params)
        #expect(result == template)
    }

    @Test("An empty template returns an empty string")
    func emptyTemplateReturnsEmpty() {
        let result = ControlPlaneStaticPods.render(template: "", parameters: params)
        #expect(result == "")
    }

    @Test("All occurrences of the same token are replaced even when it appears multiple times")
    func multipleOccurrences() {
        let template = "{{CP_APISERVER_IP}} and {{CP_APISERVER_IP}} again"
        let result = ControlPlaneStaticPods.render(template: template, parameters: params)
        #expect(!result.contains("{{"), "Tokens appearing multiple times still remain")
        #expect(result == "10.0.0.2 and 10.0.0.2 again")
    }
}

// MARK: - materialize(into:parameters:logger:) tests

@Suite("ControlPlaneStaticPods.materialize")
struct MaterializeTests {
    private let logger = Logger(label: "test.controlplane.materialize")

    private let params = ControlPlaneStaticPods.Parameters(
        apiserverIP: "192.168.200.2",
        etcdIP: "192.168.200.3",
        pkiDir: "/var/lib/kanata/pki",
        k8sVersion: "v1.36.0",
        etcdVersion: "3.5.16-0",
        etcdDataDir: "/var/lib/kanata/storage/etcd-data",
        coreDNSIP: "192.168.200.4",
        coreDNSConfigDir: "/tmp/test-coredns",
        coreDNSVersion: "1.12.1"
    )

    private func makeTmpDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("controlplane-test-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("5 files are generated (etcd / kube-apiserver / kube-controller-manager / kube-scheduler / coredns)")
    func fiveFilesGenerated() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let written = try ControlPlaneStaticPods.materialize(
            into: dir,
            parameters: params,
            logger: logger
        )

        #expect(written.count == 5, "Number of generated files is not 5: \(written.count)")

        let expectedNames = [
            "etcd.yaml", "kube-apiserver.yaml", "kube-controller-manager.yaml",
            "kube-scheduler.yaml", "coredns.yaml",
        ]
        for name in expectedNames {
            let path = (dir as NSString).appendingPathComponent(name)
            #expect(FileManager.default.fileExists(atPath: path), "File does not exist: \(name)")
        }
    }

    @Test("Generated files contain the given apiserverIP")
    func apiserverIPPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let apiserverPath = (dir as NSString).appendingPathComponent("kube-apiserver.yaml")
        let content = try String(contentsOfFile: apiserverPath, encoding: .utf8)
        #expect(content.contains("192.168.200.2"), "kube-apiserver.yaml does not contain apiserverIP")
        #expect(!content.contains("{{"), "kube-apiserver.yaml still contains unsubstituted tokens")
    }

    @Test("Generated files contain the given etcdIP")
    func etcdIPPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let etcdPath = (dir as NSString).appendingPathComponent("etcd.yaml")
        let content = try String(contentsOfFile: etcdPath, encoding: .utf8)
        #expect(content.contains("192.168.200.3"), "etcd.yaml does not contain etcdIP")
        #expect(!content.contains("{{"), "etcd.yaml still contains unsubstituted tokens")
    }

    @Test("etcd.yaml uses hostPath with etcdDataDir and does not contain emptyDir for etcd-data")
    func etcdDataDirPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let etcdPath = (dir as NSString).appendingPathComponent("etcd.yaml")
        let content = try String(contentsOfFile: etcdPath, encoding: .utf8)
        #expect(
            content.contains("/var/lib/kanata/storage/etcd-data"),
            "etcd.yaml does not contain the substituted etcdDataDir path"
        )
        #expect(
            !content.contains("emptyDir"),
            "etcd.yaml still contains emptyDir — etcd-data volume was not converted to hostPath"
        )
        #expect(!content.contains("{{ETCD_DATA_DIR}}"), "{{ETCD_DATA_DIR}} was not fully substituted in etcd.yaml")
    }

    @Test("Generated files contain the given pkiDir")
    func pkiDirPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for name in ["etcd.yaml", "kube-apiserver.yaml", "kube-controller-manager.yaml", "kube-scheduler.yaml"] {
            let path = (dir as NSString).appendingPathComponent(name)
            let content = try String(contentsOfFile: path, encoding: .utf8)
            #expect(content.contains("/var/lib/kanata/pki"), "\(name) does not contain pkiDir")
        }
    }

    @Test("Generated files contain the given k8sVersion")
    func k8sVersionPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for name in ["kube-apiserver.yaml", "kube-controller-manager.yaml", "kube-scheduler.yaml"] {
            let path = (dir as NSString).appendingPathComponent(name)
            let content = try String(contentsOfFile: path, encoding: .utf8)
            #expect(content.contains("v1.36.0"), "\(name) does not contain k8sVersion")
        }
    }

    @Test("Generated files contain the given etcdVersion")
    func etcdVersionPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let etcdPath = (dir as NSString).appendingPathComponent("etcd.yaml")
        let content = try String(contentsOfFile: etcdPath, encoding: .utf8)
        #expect(content.contains("3.5.16-0"), "etcd.yaml does not contain etcdVersion")
    }

    @Test("No \"{{\" remains in any generated file")
    func noRemainingTokens() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for name in [
            "etcd.yaml", "kube-apiserver.yaml", "kube-controller-manager.yaml",
            "kube-scheduler.yaml", "coredns.yaml",
        ] {
            let path = (dir as NSString).appendingPathComponent(name)
            let content = try String(contentsOfFile: path, encoding: .utf8)
            #expect(!content.contains("{{"), "\(name) still contains unsubstituted tokens")
        }
    }

    @Test("coredns.yaml contains coreDNSIP / coreDNSConfigDir / coreDNSVersion")
    func coreDNSTokensPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("coredns.yaml")
        let content = try String(contentsOfFile: path, encoding: .utf8)
        #expect(content.contains("192.168.200.4"), "coredns.yaml does not contain coreDNSIP")
        #expect(content.contains("/tmp/test-coredns"), "coredns.yaml does not contain coreDNSConfigDir")
        #expect(content.contains("1.12.1"), "coredns.yaml does not contain coreDNSVersion")
        #expect(!content.contains("{{"), "coredns.yaml still contains unsubstituted tokens")
    }

    @Test("destDir is created automatically even when it does not exist")
    func destDirAutoCreated() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("controlplane-autodir-\(UUID().uuidString)")
            .path
        // base does not exist — materialize should create it
        defer { try? FileManager.default.removeItem(atPath: base) }

        #expect(throws: Never.self) {
            try ControlPlaneStaticPods.materialize(into: base, parameters: params, logger: logger)
        }
        #expect(FileManager.default.fileExists(atPath: base), "destDir was not created automatically")
    }
}

// MARK: - Embedded manifest validity regression tests

@Suite("ControlPlaneStaticPods.manifest validity")
struct ManifestValidityTests {
    private let logger = Logger(label: "test.controlplane.manifest")

    private let params = ControlPlaneStaticPods.Parameters(
        apiserverIP: "192.168.200.2",
        etcdIP: "192.168.200.3",
        pkiDir: "/etc/kubernetes/pki",
        k8sVersion: "v1.36.0",
        etcdVersion: "3.5.16-0",
        etcdDataDir: "/var/lib/kanata/storage/etcd-data",
        coreDNSIP: "192.168.200.4",
        coreDNSConfigDir: "/tmp/validity-coredns",
        coreDNSVersion: "1.12.1"
    )

    private func makeTmpDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("controlplane-validity-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// (filename, expected metadata.name) pairs for each manifest.
    private let expectedManifests: [(file: String, podName: String)] = [
        ("etcd.yaml", "etcd"),
        ("kube-apiserver.yaml", "kube-apiserver"),
        ("kube-controller-manager.yaml", "kube-controller-manager"),
        ("kube-scheduler.yaml", "kube-scheduler"),
        ("coredns.yaml", "coredns"),
    ]

    @Test("etcd.yaml is parsed into core.v1.Pod by StaticPodManifestParser.parse")
    func etcdManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("etcd.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing etcd.yaml returned nil"
        )
        #expect(pod.metadata?.name == "etcd", "etcd.yaml metadata.name is invalid: \(pod.metadata?.name ?? "nil")")
    }

    @Test("kube-apiserver.yaml is parsed into core.v1.Pod by StaticPodManifestParser.parse")
    func apiserverManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("kube-apiserver.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing kube-apiserver.yaml returned nil"
        )
        #expect(
            pod.metadata?.name == "kube-apiserver",
            "kube-apiserver.yaml metadata.name is invalid: \(pod.metadata?.name ?? "nil")")
    }

    @Test("kube-controller-manager.yaml is parsed into core.v1.Pod by StaticPodManifestParser.parse")
    func controllerManagerManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("kube-controller-manager.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing kube-controller-manager.yaml returned nil"
        )
        #expect(
            pod.metadata?.name == "kube-controller-manager",
            "kube-controller-manager.yaml metadata.name is invalid: \(pod.metadata?.name ?? "nil")")
    }

    @Test("kube-scheduler.yaml is parsed into core.v1.Pod by StaticPodManifestParser.parse")
    func schedulerManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("kube-scheduler.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing kube-scheduler.yaml returned nil"
        )
        #expect(
            pod.metadata?.name == "kube-scheduler",
            "kube-scheduler.yaml metadata.name is invalid: \(pod.metadata?.name ?? "nil")")
    }

    @Test("All manifests have namespace kube-system")
    func allManifestsInKubeSystem() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for (file, podName) in expectedManifests {
            let path = (dir as NSString).appendingPathComponent(file)
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let pod = try #require(
                StaticPodManifestParser.parse(data, logger: logger),
                "Parsing \(file) returned nil"
            )
            #expect(
                pod.metadata?.namespace == "kube-system",
                "\(podName) namespace is not kube-system: \(pod.metadata?.namespace ?? "nil")")
        }
    }

    @Test("coredns.yaml is parsed into core.v1.Pod by StaticPodManifestParser.parse")
    func coreDNSManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("coredns.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing coredns.yaml returned nil"
        )
        #expect(
            pod.metadata?.name == "coredns",
            "coredns.yaml metadata.name is invalid: \(pod.metadata?.name ?? "nil")")
    }

    @Test("All manifests carry the kanata.io/static-pod: \"true\" annotation")
    func allManifestsHaveStaticPodAnnotation() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for (file, podName) in expectedManifests {
            let path = (dir as NSString).appendingPathComponent(file)
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let pod = try #require(
                StaticPodManifestParser.parse(data, logger: logger),
                "Parsing \(file) returned nil"
            )
            #expect(
                pod.metadata?.annotations?["kanata.io/static-pod"] == "true",
                "\(podName) is missing the kanata.io/static-pod annotation")
        }
    }
}
