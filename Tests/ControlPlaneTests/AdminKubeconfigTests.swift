// AdminKubeconfigTests — AdminKubeconfig ユニットテスト
//
// 対象:
//   - generate: 生成物が valid kubeconfig (apiVersion/kind/clusters/users/contexts を持つ)
//   - server が https://127.0.0.1:6443 固定(方針 Z: host-side TCP proxy 経由)
//   - ca/cert/key が base64 改行なしで埋まる
//   - 出力ファイルのパーミッションが 0600
//   - 親ディレクトリが自動作成される
//
// テストフレームワーク: Swift Testing (import Testing, @Suite/@Test/#expect)
// スタイル: Tests/ControlPlaneTests/ControlPlaneStaticPodsTests.swift に準拠

import ControlPlane
import Foundation
import Logging
import Testing
import Yams

// MARK: - AdminKubeconfig テスト

@Suite("AdminKubeconfig.generate")
struct AdminKubeconfigTests {
    private let logger = Logger(label: "test.adminkubeconfig")

    // テスト用 PKI を一時ディレクトリに生成するヘルパー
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
            apiserverIP: apiserverIP,
            outPath: outPath,
            clusterName: clusterName,
            contextName: contextName,
            userName: userName,
            logger: logger
        )

        return (pkiDir, outPath)
    }

    @Test("generate: 出力ファイルが存在する")
    func outputFileExists() throws {
        let (_, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        #expect(FileManager.default.fileExists(atPath: outPath), "admin.kubeconfig が生成されていない")
    }

    @Test("generate: 出力が apiVersion/kind を持つ valid kubeconfig")
    func validKubeconfigStructure() throws {
        let (_, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let p = try #require(parsed, "admin.kubeconfig が YAML としてパースできない")

        #expect(p["apiVersion"] as? String == "v1", "apiVersion が v1 でない")
        #expect(p["kind"] as? String == "Config", "kind が Config でない")
        #expect(p["clusters"] is [[String: Any]], "clusters がない")
        #expect(p["users"] is [[String: Any]], "users がない")
        #expect(p["contexts"] is [[String: Any]], "contexts がない")
    }

    @Test("generate: server が https://127.0.0.1:6443 固定(host proxy 経由)")
    func serverURLFormat() throws {
        // 方針 Z: admin kubeconfig の server は host-side TCP proxy 宛の 127.0.0.1 固定。
        // apiserverIP 引数の値によらず 127.0.0.1:6443 が使われることを確認する。
        let apiserverIP = "192.168.210.2"
        let (_, outPath) = try makePKIAndGenerate(apiserverIP: apiserverIP)
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        #expect(
            content.contains("https://127.0.0.1:6443"),
            "server URL が https://127.0.0.1:6443 でない"
        )
        #expect(
            !content.contains("https://\(apiserverIP):6443"),
            "server URL に apiserverIP が漏れている(127.0.0.1 固定でなければならない)"
        )
    }

    @Test("generate: ca/cert/key が base64 改行なしで埋まる")
    func base64DataFields() throws {
        let (pkiDir, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let p = try #require(parsed)

        // clusters[0].cluster.certificate-authority-data
        let clusters = try #require(p["clusters"] as? [[String: Any]])
        let cluster0 = try #require(clusters.first)
        let clusterDetail = try #require(cluster0["cluster"] as? [String: Any])
        let caData = try #require(clusterDetail["certificate-authority-data"] as? String, "certificate-authority-data がない")
        #expect(!caData.isEmpty, "certificate-authority-data が空")
        #expect(!caData.contains("\n"), "certificate-authority-data に改行が含まれる（base64 改行なし要件違反）")

        // 実際の ca.crt を base64 エンコードして一致確認
        let caCrtPath = (pkiDir as NSString).appendingPathComponent("ca.crt")
        let caCrtData = try Data(contentsOf: URL(fileURLWithPath: caCrtPath))
        let expectedCA = caCrtData.base64EncodedString(options: [])
        #expect(caData == expectedCA, "certificate-authority-data が ca.crt の base64 と一致しない")

        // users[0].user
        let users = try #require(p["users"] as? [[String: Any]])
        let user0 = try #require(users.first)
        let userDetail = try #require(user0["user"] as? [String: Any])

        let certData = try #require(userDetail["client-certificate-data"] as? String, "client-certificate-data がない")
        #expect(!certData.isEmpty, "client-certificate-data が空")
        #expect(!certData.contains("\n"), "client-certificate-data に改行がある")

        let keyData = try #require(userDetail["client-key-data"] as? String, "client-key-data がない")
        #expect(!keyData.isEmpty, "client-key-data が空")
        #expect(!keyData.contains("\n"), "client-key-data に改行がある")
    }

    @Test("generate: cluster/context/user 名が引数と一致")
    func namesMatchArguments() throws {
        let clusterName = "kanata"
        let contextName = "kanata"
        let userName    = "kanata-admin"

        let (_, outPath) = try makePKIAndGenerate(
            clusterName: clusterName,
            contextName: contextName,
            userName: userName
        )
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let content = try String(contentsOfFile: outPath, encoding: .utf8)
        let parsed = try Yams.load(yaml: content) as? [String: Any]
        let p = try #require(parsed)

        let clusters = try #require(p["clusters"] as? [[String: Any]])
        #expect(clusters.first?["name"] as? String == clusterName, "clusters[0].name が \(clusterName) でない")

        let users = try #require(p["users"] as? [[String: Any]])
        #expect(users.first?["name"] as? String == userName, "users[0].name が \(userName) でない")

        let contexts = try #require(p["contexts"] as? [[String: Any]])
        #expect(contexts.first?["name"] as? String == contextName, "contexts[0].name が \(contextName) でない")

        #expect(p["current-context"] as? String == contextName, "current-context が \(contextName) でない")
    }

    @Test("generate: 出力ファイルのパーミッションが 0600")
    func outputPermission() throws {
        let (_, outPath) = try makePKIAndGenerate()
        defer { try? FileManager.default.removeItem(atPath: (outPath as NSString).deletingLastPathComponent) }

        let attrs = try FileManager.default.attributesOfItem(atPath: outPath)
        let perm = attrs[.posixPermissions] as? Int
        #expect(perm == 0o600, "admin.kubeconfig のパーミッションが 0600 でない: \(String(format: "%04o", perm ?? 0))")
    }

    @Test("generate: 親ディレクトリが自動作成される")
    func parentDirAutoCreated() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("adminkube-dir-\(UUID().uuidString)")
            .path
        let pkiDir = (base as NSString).appendingPathComponent("pki")
        // outPath の親 (nested/sub) は事前に作らない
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
                apiserverIP: "192.168.210.2",
                outPath: outPath,
                clusterName: "kanata",
                contextName: "kanata",
                userName: "kanata-admin",
                logger: logger
            )
        }
        #expect(FileManager.default.fileExists(atPath: outPath), "outPath が生成されていない")
    }
}
