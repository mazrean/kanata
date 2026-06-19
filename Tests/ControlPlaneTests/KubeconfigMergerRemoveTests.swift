// KubeconfigMergerRemoveTests — KubeconfigMerger.removeCluster ユニットテスト
//
// 対象:
//   (a) 既存 cluster/user/context trio を削除しても他エントリが温存される（非破壊）
//   (b) current-context が削除対象と一致する場合だけ "" に設定される
//       — 一致しない場合は current-context は変わらない
//   (c) エントリが存在しない場合は no-op（冪等）
//   (d) ファイルが存在しない場合は no-op（ファイルは作成されない）
//
// テストフレームワーク: Swift Testing (import Testing, @Suite/@Test/#expect)
// スタイル: KubeconfigMergerTests.swift に準拠

import ControlPlane
import Foundation
import Logging
import Testing
import Yams

// MARK: - ヘルパー (remove テスト専用; KubeconfigMergerTests.swift の private ヘルパーと独立)

private func rmTmpFile(suffix: String = "") -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("kube-remove-\(UUID().uuidString)\(suffix)")
        .path
}

private func rmWriteYAML(_ obj: Any, to path: String) throws {
    let yaml = try Yams.dump(object: obj)
    try yaml.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))
}

private func rmLoadYAML(_ path: String) throws -> [String: Any] {
    let content = try String(contentsOfFile: path, encoding: .utf8)
    return (try Yams.load(yaml: content) as? [String: Any]) ?? [:]
}

private func rmMakeKubeconfig(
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

private func rmClusterEntry(name: String, server: String) -> [String: Any] {
    ["name": name, "cluster": ["server": server, "certificate-authority-data": "FAKE"]]
}

private func rmUserEntry(name: String) -> [String: Any] {
    ["name": name, "user": ["client-certificate-data": "FAKE", "client-key-data": "FAKE"]]
}

private func rmContextEntry(name: String, cluster: String, user: String) -> [String: Any] {
    ["name": name, "context": ["cluster": cluster, "user": user]]
}

// MARK: - KubeconfigMerger.removeCluster テスト

@Suite("KubeconfigMerger.removeCluster")
struct KubeconfigMergerRemoveTests {
    private let logger = Logger(label: "test.kubeconfig.remove")

    // MARK: - (a) 非破壊: 他エントリが温存される

    @Test("(a) 削除対象以外の cluster/user/context が温存される")
    func otherEntriesPreservedAfterRemove() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-a")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        // kind と kanata-dev の 2 クラスタを持つ kubeconfig
        let initial = rmMakeKubeconfig(
            clusters: [
                rmClusterEntry(name: "kind", server: "https://127.0.0.1:6443"),
                rmClusterEntry(name: "kanata-dev", server: "https://192.168.100.2:6443"),
            ],
            users: [
                rmUserEntry(name: "kind-admin"),
                rmUserEntry(name: "kanata-dev-admin"),
            ],
            contexts: [
                rmContextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin"),
                rmContextEntry(name: "kanata-dev", cluster: "kanata-dev", user: "kanata-dev-admin"),
            ],
            currentContext: "kind-kind"
        )
        try rmWriteYAML(initial, to: kubeconfigPath)

        // kanata-dev だけ削除
        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        let result = try rmLoadYAML(kubeconfigPath)

        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames.contains("kind"), "kind cluster が消えた")
        #expect(!clusterNames.contains("kanata-dev"), "kanata-dev cluster が残っている")

        let userNames = (result["users"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(userNames.contains("kind-admin"), "kind-admin が消えた")
        #expect(!userNames.contains("kanata-dev-admin"), "kanata-dev-admin が残っている")

        let contextNames = (result["contexts"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(contextNames.contains("kind-kind"), "kind-kind context が消えた")
        #expect(!contextNames.contains("kanata-dev"), "kanata-dev context が残っている")
    }

    // MARK: - (b) current-context — 一致する場合は "" に

    @Test("(b-1) current-context が削除対象と一致する場合は \"\" に設定される")
    func currentContextClearedWhenMatches() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-b1")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        let initial = rmMakeKubeconfig(
            clusters: [rmClusterEntry(name: "kanata-dev", server: "https://192.168.100.2:6443")],
            users: [rmUserEntry(name: "kanata-dev-admin")],
            contexts: [rmContextEntry(name: "kanata-dev", cluster: "kanata-dev", user: "kanata-dev-admin")],
            currentContext: "kanata-dev"   // 削除対象と一致
        )
        try rmWriteYAML(initial, to: kubeconfigPath)

        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        let result = try rmLoadYAML(kubeconfigPath)
        let cc = result["current-context"] as? String
        #expect(cc == "", "current-context が削除対象と一致したのに \"\" になっていない: \(String(describing: cc))")
    }

    @Test("(b-2) current-context が削除対象と一致しない場合は変わらない")
    func currentContextUnchangedWhenNoMatch() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-b2")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        let initial = rmMakeKubeconfig(
            clusters: [
                rmClusterEntry(name: "kind", server: "https://127.0.0.1:6443"),
                rmClusterEntry(name: "kanata-dev", server: "https://192.168.100.2:6443"),
            ],
            users: [
                rmUserEntry(name: "kind-admin"),
                rmUserEntry(name: "kanata-dev-admin"),
            ],
            contexts: [
                rmContextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin"),
                rmContextEntry(name: "kanata-dev", cluster: "kanata-dev", user: "kanata-dev-admin"),
            ],
            currentContext: "kind-kind"   // 削除対象と不一致
        )
        try rmWriteYAML(initial, to: kubeconfigPath)

        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        let result = try rmLoadYAML(kubeconfigPath)
        let cc = result["current-context"] as? String
        #expect(cc == "kind-kind", "current-context が変わった: \(String(describing: cc))")
    }

    // MARK: - (c) 冪等: エントリが存在しない場合は no-op

    @Test("(c-1) 指定エントリが存在しない場合は kubeconfig が変わらない（冪等）")
    func idempotentWhenEntryAbsent() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-c1")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        // kanata-dev を持たない kubeconfig
        let initial = rmMakeKubeconfig(
            clusters: [rmClusterEntry(name: "kind", server: "https://127.0.0.1:6443")],
            users: [rmUserEntry(name: "kind-admin")],
            contexts: [rmContextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin")],
            currentContext: "kind-kind"
        )
        try rmWriteYAML(initial, to: kubeconfigPath)

        // 存在しないエントリへの削除操作
        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        let result = try rmLoadYAML(kubeconfigPath)

        // kind エントリが温存されている
        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames == ["kind"], "kind cluster が変化した: \(clusterNames)")

        let userNames = (result["users"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(userNames == ["kind-admin"], "kind-admin が変化した: \(userNames)")

        let contextNames = (result["contexts"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(contextNames == ["kind-kind"], "kind-kind context が変化した: \(contextNames)")

        let cc = result["current-context"] as? String
        #expect(cc == "kind-kind", "current-context が変化した: \(String(describing: cc))")
    }

    @Test("(c-2) 同じ removeCluster を 2 回呼んでもエラーにならない（冪等）")
    func idempotentOnSecondRemove() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-c2")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        let initial = rmMakeKubeconfig(
            clusters: [
                rmClusterEntry(name: "kind", server: "https://127.0.0.1:6443"),
                rmClusterEntry(name: "kanata-dev", server: "https://192.168.100.2:6443"),
            ],
            users: [
                rmUserEntry(name: "kind-admin"),
                rmUserEntry(name: "kanata-dev-admin"),
            ],
            contexts: [
                rmContextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin"),
                rmContextEntry(name: "kanata-dev", cluster: "kanata-dev", user: "kanata-dev-admin"),
            ],
            currentContext: "kind-kind"
        )
        try rmWriteYAML(initial, to: kubeconfigPath)

        // 1 回目
        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        // 2 回目: エントリはもう存在しない → no-op
        #expect(throws: Never.self) {
            try KubeconfigMerger.removeCluster(
                contextName: "kanata-dev",
                clusterName: "kanata-dev",
                userName: "kanata-dev-admin",
                from: kubeconfigPath,
                logger: logger
            )
        }

        let result = try rmLoadYAML(kubeconfigPath)
        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames == ["kind"], "2 回目削除後に kind cluster が変化した: \(clusterNames)")
    }

    // MARK: - (d) ファイルが存在しない場合は no-op

    @Test("(d) ファイルが存在しない場合はエラーにならず、ファイルも作成されない")
    func noopWhenFileAbsent() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-d-missing")
        // ファイルは作成しない

        #expect(throws: Never.self) {
            try KubeconfigMerger.removeCluster(
                contextName: "kanata-dev",
                clusterName: "kanata-dev",
                userName: "kanata-dev-admin",
                from: kubeconfigPath,
                logger: logger
            )
        }

        // ファイルが作成されていないことを確認
        #expect(
            !FileManager.default.fileExists(atPath: kubeconfigPath),
            "ファイルが存在しないのに removeCluster がファイルを作成した"
        )
    }

    // MARK: - パーミッション確認

    @Test("削除後のファイルのパーミッションが 0600")
    func removeOutputPermission() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-perm")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        let initial = rmMakeKubeconfig(
            clusters: [
                rmClusterEntry(name: "kind", server: "https://127.0.0.1:6443"),
                rmClusterEntry(name: "kanata-dev", server: "https://192.168.100.2:6443"),
            ],
            users: [
                rmUserEntry(name: "kind-admin"),
                rmUserEntry(name: "kanata-dev-admin"),
            ],
            contexts: [
                rmContextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin"),
                rmContextEntry(name: "kanata-dev", cluster: "kanata-dev", user: "kanata-dev-admin"),
            ],
            currentContext: "kind-kind"
        )
        try rmWriteYAML(initial, to: kubeconfigPath)

        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        let attrs = try FileManager.default.attributesOfItem(atPath: kubeconfigPath)
        let perm = attrs[.posixPermissions] as? Int
        #expect(perm == 0o600, "削除後のパーミッションが 0600 でない: \(String(format: "%04o", perm ?? 0))")
    }
}
