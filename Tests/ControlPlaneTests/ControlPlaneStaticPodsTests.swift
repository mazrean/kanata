// ControlPlaneStaticPodsTests — ControlPlaneStaticPods ユニット・結合テスト
//
// 対象:
//   - render(template:parameters:) の全8トークン置換と残留 "{{" 検出
//   - materialize(into:parameters:logger:) の 5 ファイル生成と内容検証
//   - 生成 YAML の StaticPodManifestParser.parse 可能性(埋め込み manifest 妥当性回帰)
//
// テストフレームワーク: Swift Testing (import Testing, @Suite/@Test/#expect)
// スタイル: Tests/StaticPodSourceTests/StaticPodSourceTests.swift に準拠

import ControlPlane
import Foundation
import Logging
import StaticPodSource
import Testing

// MARK: - render(template:parameters:) テスト

@Suite("ControlPlaneStaticPods.render")
struct RenderTests {

    private let params = ControlPlaneStaticPods.Parameters(
        apiserverIP: "10.0.0.2",
        etcdIP: "10.0.0.3",
        pkiDir: "/etc/kubernetes/pki",
        k8sVersion: "v1.36.0",
        etcdVersion: "3.5.16-0",
        coreDNSIP: "10.0.0.4",
        coreDNSConfigDir: "/tmp/coredns",
        coreDNSVersion: "1.12.1"
    )

    @Test("全8トークンが置換され、出力に \"{{\" が残らない")
    func allTokensReplaced() {
        let template = """
        apiserver: {{CP_APISERVER_IP}}
        etcd: {{CP_ETCD_IP}}
        pki: {{PKI_DIR}}
        k8s: {{K8S_VERSION}}
        etcd-ver: {{ETCD_VERSION}}
        dns-ip: {{CP_DNS_IP}}
        dns-dir: {{COREDNS_CONFIG_DIR}}
        dns-ver: {{COREDNS_VERSION}}
        """
        let result = ControlPlaneStaticPods.render(template: template, parameters: params)
        #expect(!result.contains("{{"))
        #expect(result.contains("10.0.0.2"), "CP_APISERVER_IP が置換されていない")
        #expect(result.contains("10.0.0.3"), "CP_ETCD_IP が置換されていない")
        #expect(result.contains("/etc/kubernetes/pki"), "PKI_DIR が置換されていない")
        #expect(result.contains("v1.36.0"), "K8S_VERSION が置換されていない")
        #expect(result.contains("3.5.16-0"), "ETCD_VERSION が置換されていない")
        #expect(result.contains("10.0.0.4"), "CP_DNS_IP が置換されていない")
        #expect(result.contains("/tmp/coredns"), "COREDNS_CONFIG_DIR が置換されていない")
        #expect(result.contains("1.12.1"), "COREDNS_VERSION が置換されていない")
    }

    @Test("{{CP_APISERVER_IP}} が apiserverIP に置換される")
    func apiserverIPToken() {
        let result = ControlPlaneStaticPods.render(
            template: "addr={{CP_APISERVER_IP}}",
            parameters: params
        )
        #expect(result == "addr=10.0.0.2")
    }

    @Test("{{CP_ETCD_IP}} が etcdIP に置換される")
    func etcdIPToken() {
        let result = ControlPlaneStaticPods.render(
            template: "addr={{CP_ETCD_IP}}",
            parameters: params
        )
        #expect(result == "addr=10.0.0.3")
    }

    @Test("{{PKI_DIR}} が pkiDir に置換される")
    func pkiDirToken() {
        let result = ControlPlaneStaticPods.render(
            template: "path={{PKI_DIR}}",
            parameters: params
        )
        #expect(result == "path=/etc/kubernetes/pki")
    }

    @Test("{{K8S_VERSION}} が k8sVersion に置換される")
    func k8sVersionToken() {
        let result = ControlPlaneStaticPods.render(
            template: "image=registry.k8s.io/kube-apiserver:{{K8S_VERSION}}",
            parameters: params
        )
        #expect(result == "image=registry.k8s.io/kube-apiserver:v1.36.0")
    }

    @Test("{{ETCD_VERSION}} が etcdVersion に置換される")
    func etcdVersionToken() {
        let result = ControlPlaneStaticPods.render(
            template: "image=registry.k8s.io/etcd:{{ETCD_VERSION}}",
            parameters: params
        )
        #expect(result == "image=registry.k8s.io/etcd:3.5.16-0")
    }

    @Test("トークンが含まれないテンプレートはそのまま返る")
    func noTokensPassthrough() {
        let template = "no tokens here"
        let result = ControlPlaneStaticPods.render(template: template, parameters: params)
        #expect(result == template)
    }

    @Test("空テンプレートは空文字列を返す")
    func emptyTemplateReturnsEmpty() {
        let result = ControlPlaneStaticPods.render(template: "", parameters: params)
        #expect(result == "")
    }

    @Test("同一トークンが複数回出現してもすべて置換される")
    func multipleOccurrences() {
        let template = "{{CP_APISERVER_IP}} and {{CP_APISERVER_IP}} again"
        let result = ControlPlaneStaticPods.render(template: template, parameters: params)
        #expect(!result.contains("{{"), "複数出現トークンが残留している")
        #expect(result == "10.0.0.2 and 10.0.0.2 again")
    }
}

// MARK: - materialize(into:parameters:logger:) テスト

@Suite("ControlPlaneStaticPods.materialize")
struct MaterializeTests {
    private let logger = Logger(label: "test.controlplane.materialize")

    private let params = ControlPlaneStaticPods.Parameters(
        apiserverIP: "192.168.200.2",
        etcdIP: "192.168.200.3",
        pkiDir: "/var/lib/kanata/pki",
        k8sVersion: "v1.36.0",
        etcdVersion: "3.5.16-0",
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

    @Test("5 ファイルが生成される (etcd / kube-apiserver / kube-controller-manager / kube-scheduler / coredns)")
    func fiveFilesGenerated() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let written = try ControlPlaneStaticPods.materialize(
            into: dir,
            parameters: params,
            logger: logger
        )

        #expect(written.count == 5, "生成ファイル数が 5 でない: \(written.count)")

        let expectedNames = [
            "etcd.yaml", "kube-apiserver.yaml", "kube-controller-manager.yaml",
            "kube-scheduler.yaml", "coredns.yaml",
        ]
        for name in expectedNames {
            let path = (dir as NSString).appendingPathComponent(name)
            #expect(FileManager.default.fileExists(atPath: path), "ファイルが存在しない: \(name)")
        }
    }

    @Test("生成ファイルに渡した apiserverIP が含まれる")
    func apiserverIPPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let apiserverPath = (dir as NSString).appendingPathComponent("kube-apiserver.yaml")
        let content = try String(contentsOfFile: apiserverPath, encoding: .utf8)
        #expect(content.contains("192.168.200.2"), "kube-apiserver.yaml に apiserverIP が含まれない")
        #expect(!content.contains("{{"), "kube-apiserver.yaml に未置換トークンが残っている")
    }

    @Test("生成ファイルに渡した etcdIP が含まれる")
    func etcdIPPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let etcdPath = (dir as NSString).appendingPathComponent("etcd.yaml")
        let content = try String(contentsOfFile: etcdPath, encoding: .utf8)
        #expect(content.contains("192.168.200.3"), "etcd.yaml に etcdIP が含まれない")
        #expect(!content.contains("{{"), "etcd.yaml に未置換トークンが残っている")
    }

    @Test("生成ファイルに渡した pkiDir が含まれる")
    func pkiDirPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for name in ["etcd.yaml", "kube-apiserver.yaml", "kube-controller-manager.yaml", "kube-scheduler.yaml"] {
            let path = (dir as NSString).appendingPathComponent(name)
            let content = try String(contentsOfFile: path, encoding: .utf8)
            #expect(content.contains("/var/lib/kanata/pki"), "\(name) に pkiDir が含まれない")
        }
    }

    @Test("生成ファイルに渡した k8sVersion が含まれる")
    func k8sVersionPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for name in ["kube-apiserver.yaml", "kube-controller-manager.yaml", "kube-scheduler.yaml"] {
            let path = (dir as NSString).appendingPathComponent(name)
            let content = try String(contentsOfFile: path, encoding: .utf8)
            #expect(content.contains("v1.36.0"), "\(name) に k8sVersion が含まれない")
        }
    }

    @Test("生成ファイルに渡した etcdVersion が含まれる")
    func etcdVersionPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let etcdPath = (dir as NSString).appendingPathComponent("etcd.yaml")
        let content = try String(contentsOfFile: etcdPath, encoding: .utf8)
        #expect(content.contains("3.5.16-0"), "etcd.yaml に etcdVersion が含まれない")
    }

    @Test("全生成ファイルに \"{{\" が残らない")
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
            #expect(!content.contains("{{"), "\(name) に未置換トークンが残っている")
        }
    }

    @Test("coredns.yaml に coreDNSIP / coreDNSConfigDir / coreDNSVersion が含まれる")
    func coreDNSTokensPresent() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("coredns.yaml")
        let content = try String(contentsOfFile: path, encoding: .utf8)
        #expect(content.contains("192.168.200.4"), "coredns.yaml に coreDNSIP が含まれない")
        #expect(content.contains("/tmp/test-coredns"), "coredns.yaml に coreDNSConfigDir が含まれない")
        #expect(content.contains("1.12.1"), "coredns.yaml に coreDNSVersion が含まれない")
        #expect(!content.contains("{{"), "coredns.yaml に未置換トークンが残っている")
    }

    @Test("destDir が存在しない場合でも自動作成される")
    func destDirAutoCreated() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("controlplane-autodir-\(UUID().uuidString)")
            .path
        // base は存在しない — materialize が作るはず
        defer { try? FileManager.default.removeItem(atPath: base) }

        #expect(throws: Never.self) {
            try ControlPlaneStaticPods.materialize(into: base, parameters: params, logger: logger)
        }
        #expect(FileManager.default.fileExists(atPath: base), "destDir が自動作成されていない")
    }
}

// MARK: - 埋め込み manifest 妥当性回帰テスト

@Suite("ControlPlaneStaticPods.manifest validity")
struct ManifestValidityTests {
    private let logger = Logger(label: "test.controlplane.manifest")

    private let params = ControlPlaneStaticPods.Parameters(
        apiserverIP: "192.168.200.2",
        etcdIP: "192.168.200.3",
        pkiDir: "/etc/kubernetes/pki",
        k8sVersion: "v1.36.0",
        etcdVersion: "3.5.16-0",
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

    /// 各 manifest の (ファイル名, 期待する metadata.name) ペア。
    private let expectedManifests: [(file: String, podName: String)] = [
        ("etcd.yaml", "etcd"),
        ("kube-apiserver.yaml", "kube-apiserver"),
        ("kube-controller-manager.yaml", "kube-controller-manager"),
        ("kube-scheduler.yaml", "kube-scheduler"),
        ("coredns.yaml", "coredns"),
    ]

    @Test("etcd.yaml が StaticPodManifestParser.parse で core.v1.Pod になる")
    func etcdManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("etcd.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "etcd.yaml のパースが nil を返した"
        )
        #expect(pod.metadata?.name == "etcd", "etcd.yaml の metadata.name が不正: \(pod.metadata?.name ?? "nil")")
    }

    @Test("kube-apiserver.yaml が StaticPodManifestParser.parse で core.v1.Pod になる")
    func apiserverManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("kube-apiserver.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "kube-apiserver.yaml のパースが nil を返した"
        )
        #expect(pod.metadata?.name == "kube-apiserver",
                "kube-apiserver.yaml の metadata.name が不正: \(pod.metadata?.name ?? "nil")")
    }

    @Test("kube-controller-manager.yaml が StaticPodManifestParser.parse で core.v1.Pod になる")
    func controllerManagerManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("kube-controller-manager.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "kube-controller-manager.yaml のパースが nil を返した"
        )
        #expect(pod.metadata?.name == "kube-controller-manager",
                "kube-controller-manager.yaml の metadata.name が不正: \(pod.metadata?.name ?? "nil")")
    }

    @Test("kube-scheduler.yaml が StaticPodManifestParser.parse で core.v1.Pod になる")
    func schedulerManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("kube-scheduler.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "kube-scheduler.yaml のパースが nil を返した"
        )
        #expect(pod.metadata?.name == "kube-scheduler",
                "kube-scheduler.yaml の metadata.name が不正: \(pod.metadata?.name ?? "nil")")
    }

    @Test("全 manifest が namespace kube-system を持つ")
    func allManifestsInKubeSystem() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for (file, podName) in expectedManifests {
            let path = (dir as NSString).appendingPathComponent(file)
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let pod = try #require(
                StaticPodManifestParser.parse(data, logger: logger),
                "\(file) のパースが nil を返した"
            )
            #expect(pod.metadata?.namespace == "kube-system",
                    "\(podName) の namespace が kube-system でない: \(pod.metadata?.namespace ?? "nil")")
        }
    }

    @Test("coredns.yaml が StaticPodManifestParser.parse で core.v1.Pod になる")
    func coreDNSManifestParseable() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        let path = (dir as NSString).appendingPathComponent("coredns.yaml")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "coredns.yaml のパースが nil を返した"
        )
        #expect(pod.metadata?.name == "coredns",
                "coredns.yaml の metadata.name が不正: \(pod.metadata?.name ?? "nil")")
    }

    @Test("全 manifest に kanata.io/static-pod: \"true\" アノテーションが付いている")
    func allManifestsHaveStaticPodAnnotation() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        _ = try ControlPlaneStaticPods.materialize(into: dir, parameters: params, logger: logger)

        for (file, podName) in expectedManifests {
            let path = (dir as NSString).appendingPathComponent(file)
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let pod = try #require(
                StaticPodManifestParser.parse(data, logger: logger),
                "\(file) のパースが nil を返した"
            )
            #expect(pod.metadata?.annotations?["kanata.io/static-pod"] == "true",
                    "\(podName) に kanata.io/static-pod アノテーションがない")
        }
    }
}
