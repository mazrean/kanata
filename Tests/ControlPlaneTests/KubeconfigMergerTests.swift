// KubeconfigMergerTests — KubeconfigMerger ユニットテスト
//
// 対象:
//   - 既存 context を含む kubeconfig へのマージ後:
//     (a) 既存 entry が温存される
//     (b) current-context が不変
//     (c) kanata の cluster/user/context が追加される
//     (d) 2 回マージしても重複しない（冪等）
//   - エッジケース: 空ファイル / ファイル不在 / current-context 無し
//
// テストフレームワーク: Swift Testing (import Testing, @Suite/@Test/#expect)
// スタイル: Tests/ControlPlaneTests/ControlPlaneStaticPodsTests.swift に準拠

import ControlPlane
import Foundation
import Logging
import Testing
import Yams

// MARK: - ヘルパー

private func tmpFile(suffix: String = "") -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("kube-merge-\(UUID().uuidString)\(suffix)")
        .path
}

private func writeYAML(_ obj: Any, to path: String) throws {
    let yaml = try Yams.dump(object: obj)
    try yaml.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))
}

private func loadYAML(_ path: String) throws -> [String: Any] {
    let content = try String(contentsOfFile: path, encoding: .utf8)
    return (try Yams.load(yaml: content) as? [String: Any]) ?? [:]
}

/// minimal kubeconfig オブジェクト（テスト用）
private func makeKubeconfig(
    clusters: [[String: Any]] = [],
    users: [[String: Any]] = [],
    contexts: [[String: Any]] = [],
    currentContext: String? = nil
) -> [String: Any] {
    var obj: [String: Any] = [
        "apiVersion": "v1",
        "kind": "Config",
        "clusters": clusters,
        "users": users,
        "contexts": contexts,
        "preferences": [String: Any](),
    ]
    if let cc = currentContext {
        obj["current-context"] = cc
    }
    return obj
}

private func clusterEntry(name: String, server: String) -> [String: Any] {
    ["name": name, "cluster": ["server": server, "certificate-authority-data": "FAKE"]]
}

private func userEntry(name: String) -> [String: Any] {
    ["name": name, "user": ["client-certificate-data": "FAKE", "client-key-data": "FAKE"]]
}

private func contextEntry(name: String, cluster: String, user: String) -> [String: Any] {
    ["name": name, "context": ["cluster": cluster, "user": user]]
}

// MARK: - 基本マージテスト

@Suite("KubeconfigMerger.mergeNonDestructive — 基本マージ")
struct KubeconfigMergerBasicTests {
    private let logger = Logger(label: "test.kubeconfig.merge")

    @Test("(a) 既存 entry が温存される")
    func existingEntriesPreserved() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile()
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        // 既存 kubeconfig (kind クラスタ)
        let existing = makeKubeconfig(
            clusters: [clusterEntry(name: "kind", server: "https://127.0.0.1:6443")],
            users: [userEntry(name: "kind-admin")],
            contexts: [contextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin")],
            currentContext: "kind-kind"
        )
        try writeYAML(existing, to: userKubeconfig)

        // admin kubeconfig (kanata クラスタ)
        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        let result = try loadYAML(userKubeconfig)
        let clusters = result["clusters"] as? [[String: Any]] ?? []
        let clusterNames = clusters.compactMap { $0["name"] as? String }
        #expect(clusterNames.contains("kind"), "既存の kind cluster が消えた")
        #expect(clusterNames.contains("kanata"), "kanata cluster が追加されていない")

        let users = result["users"] as? [[String: Any]] ?? []
        let userNames = users.compactMap { $0["name"] as? String }
        #expect(userNames.contains("kind-admin"), "既存の kind-admin が消えた")
        #expect(userNames.contains("kanata-admin"), "kanata-admin が追加されていない")

        let contexts = result["contexts"] as? [[String: Any]] ?? []
        let contextNames = contexts.compactMap { $0["name"] as? String }
        #expect(contextNames.contains("kind-kind"), "既存の kind-kind context が消えた")
        #expect(contextNames.contains("kanata"), "kanata context が追加されていない")
    }

    @Test("(b) current-context が不変")
    func currentContextUnchanged() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile()
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        let existing = makeKubeconfig(
            clusters: [clusterEntry(name: "kind", server: "https://127.0.0.1:6443")],
            users: [userEntry(name: "kind-admin")],
            contexts: [contextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin")],
            currentContext: "kind-kind"
        )
        try writeYAML(existing, to: userKubeconfig)

        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        let result = try loadYAML(userKubeconfig)
        let cc = result["current-context"] as? String
        #expect(cc == "kind-kind", "current-context が変わった: \(String(describing: cc))")
    }

    @Test("(c) kanata の cluster/user/context が追加される")
    func kanataEntriesAdded() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile()
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        let existing = makeKubeconfig(currentContext: "other")
        try writeYAML(existing, to: userKubeconfig)

        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        let result = try loadYAML(userKubeconfig)
        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let userNames    = (result["users"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let contextNames = (result["contexts"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }

        #expect(clusterNames.contains("kanata"), "kanata cluster が追加されていない")
        #expect(userNames.contains("kanata-admin"), "kanata-admin が追加されていない")
        #expect(contextNames.contains("kanata"), "kanata context が追加されていない")
    }

    @Test("(d) 2 回マージしても重複しない（冪等）")
    func idempotentOnSecondMerge() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile()
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        let existing = makeKubeconfig(
            clusters: [clusterEntry(name: "kind", server: "https://127.0.0.1:6443")],
            users: [userEntry(name: "kind-admin")],
            contexts: [contextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin")],
            currentContext: "kind-kind"
        )
        try writeYAML(existing, to: userKubeconfig)

        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        // 1 回目
        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        // 2 回目
        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        let result = try loadYAML(userKubeconfig)
        let clusters = result["clusters"] as? [[String: Any]] ?? []
        let kanataCount = clusters.filter { ($0["name"] as? String) == "kanata" }.count
        #expect(kanataCount == 1, "kanata cluster が重複している: \(kanataCount) 件")

        let users = result["users"] as? [[String: Any]] ?? []
        let kanataAdminCount = users.filter { ($0["name"] as? String) == "kanata-admin" }.count
        #expect(kanataAdminCount == 1, "kanata-admin が重複している: \(kanataAdminCount) 件")

        let contexts = result["contexts"] as? [[String: Any]] ?? []
        let kanataCtxCount = contexts.filter { ($0["name"] as? String) == "kanata" }.count
        #expect(kanataCtxCount == 1, "kanata context が重複している: \(kanataCtxCount) 件")
    }
}

// MARK: - エッジケーステスト

@Suite("KubeconfigMerger.mergeNonDestructive — エッジケース")
struct KubeconfigMergerEdgeCaseTests {
    private let logger = Logger(label: "test.kubeconfig.edge")

    @Test("ファイル不在: userKubeconfigPath が存在しない場合、新規作成される")
    func createsFileWhenAbsent() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("kube-absent-\(UUID().uuidString)")
            .path
        let userKubeconfig = (base as NSString).appendingPathComponent("new/config")
        let adminKubeconfig = tmpFile(suffix: "-admin")
        defer {
            try? FileManager.default.removeItem(atPath: base)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        #expect(FileManager.default.fileExists(atPath: userKubeconfig), "userKubeconfigPath が作成されていない")
        let result = try loadYAML(userKubeconfig)
        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames.contains("kanata"), "新規作成ファイルに kanata cluster が入っていない")
    }

    @Test("空ファイル: userKubeconfigPath が空の場合でもエラーにならない")
    func emptyFileHandled() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile(suffix: "-admin")
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        // 空ファイルを作成
        try "".write(toFile: userKubeconfig, atomically: true, encoding: .utf8)

        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        #expect(throws: Never.self) {
            try KubeconfigMerger.mergeNonDestructive(
                adminKubeconfigPath: adminKubeconfig,
                into: userKubeconfig,
                logger: logger
            )
        }

        let result = try loadYAML(userKubeconfig)
        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames.contains("kanata"), "空ファイルへのマージ後に kanata cluster がない")
    }

    @Test("current-context 無し: userKubeconfig に current-context がない場合、マージ後も current-context 未設定")
    func currentContextAbsentRemainsAbsent() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile(suffix: "-admin")
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        // current-context キーを持たない kubeconfig
        let existing = makeKubeconfig(
            clusters: [clusterEntry(name: "other", server: "https://1.2.3.4:6443")],
            users: [userEntry(name: "other-admin")],
            contexts: [contextEntry(name: "other", cluster: "other", user: "other-admin")]
            // currentContext: nil — キーを設定しない
        )
        try writeYAML(existing, to: userKubeconfig)

        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        let result = try loadYAML(userKubeconfig)
        // current-context は未設定のままかどうか（nil または "other" の前の状態）
        // 設計契約: current-context は変更しない。既存が nil なら nil のまま。
        let cc = result["current-context"]
        #expect(cc == nil, "current-context が無い状態でマージしたのに current-context が設定された: \(String(describing: cc))")
    }

    @Test("パーミッション: マージ後の userKubeconfigPath が 0600")
    func mergeOutputPermission() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile(suffix: "-admin")
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        let existing = makeKubeconfig(currentContext: "other")
        try writeYAML(existing, to: userKubeconfig)

        let admin = makeKubeconfig(
            clusters: [clusterEntry(name: "kanata", server: "https://192.168.210.2:6443")],
            users: [userEntry(name: "kanata-admin")],
            contexts: [contextEntry(name: "kanata", cluster: "kanata", user: "kanata-admin")],
            currentContext: "kanata"
        )
        try writeYAML(admin, to: adminKubeconfig)

        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        let attrs = try FileManager.default.attributesOfItem(atPath: userKubeconfig)
        let perm = attrs[.posixPermissions] as? Int
        #expect(perm == 0o600, "マージ後のパーミッションが 0600 でない: \(String(format: "%04o", perm ?? 0))")
    }
}
