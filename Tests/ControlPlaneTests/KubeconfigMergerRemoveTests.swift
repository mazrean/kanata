// KubeconfigMergerRemoveTests — KubeconfigMerger.removeCluster unit tests
//
// Coverage:
//   (a) removing a cluster/user/context trio preserves other entries (non-destructive)
//   (b) current-context is set to "" only when it matches the removed entry
//       — current-context is unchanged when there is no match
//   (c) no-op when the entry does not exist (idempotent)
//   (d) no-op when the file does not exist (file is not created)
//
// Test framework: Swift Testing (import Testing, @Suite/@Test/#expect)
// Style: follows KubeconfigMergerTests.swift

import ControlPlane
import Foundation
import Logging
import Testing
import Yams

// MARK: - Helpers (remove tests only; independent from the private helpers in KubeconfigMergerTests.swift)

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

// MARK: - KubeconfigMerger.removeCluster tests

@Suite("KubeconfigMerger.removeCluster")
struct KubeconfigMergerRemoveTests {
    private let logger = Logger(label: "test.kubeconfig.remove")

    // MARK: - (a) Non-destructive: other entries are preserved

    @Test("(a) cluster/user/context not targeted for removal are preserved")
    func otherEntriesPreservedAfterRemove() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-a")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        // kubeconfig with 2 clusters: kind and kanata-dev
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

        // Remove only kanata-dev
        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        let result = try rmLoadYAML(kubeconfigPath)

        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames.contains("kind"), "kind cluster was removed")
        #expect(!clusterNames.contains("kanata-dev"), "kanata-dev cluster still exists")

        let userNames = (result["users"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(userNames.contains("kind-admin"), "kind-admin was removed")
        #expect(!userNames.contains("kanata-dev-admin"), "kanata-dev-admin still exists")

        let contextNames = (result["contexts"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(contextNames.contains("kind-kind"), "kind-kind context was removed")
        #expect(!contextNames.contains("kanata-dev"), "kanata-dev context still exists")
    }

    // MARK: - (b) current-context — cleared to "" when it matches

    @Test("(b-1) current-context is set to \"\" when it matches the removed entry")
    func currentContextClearedWhenMatches() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-b1")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        let initial = rmMakeKubeconfig(
            clusters: [rmClusterEntry(name: "kanata-dev", server: "https://192.168.100.2:6443")],
            users: [rmUserEntry(name: "kanata-dev-admin")],
            contexts: [rmContextEntry(name: "kanata-dev", cluster: "kanata-dev", user: "kanata-dev-admin")],
            currentContext: "kanata-dev"   // matches the removed entry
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
        #expect(cc == "", "current-context was not set to \"\" even though it matched the removed entry: \(String(describing: cc))")
    }

    @Test("(b-2) current-context is unchanged when it does not match the removed entry")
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
            currentContext: "kind-kind"   // does not match the removed entry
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
        #expect(cc == "kind-kind", "current-context changed: \(String(describing: cc))")
    }

    // MARK: - (c) Idempotent: no-op when the entry does not exist

    @Test("(c-1) kubeconfig is unchanged when the specified entry does not exist (idempotent)")
    func idempotentWhenEntryAbsent() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-c1")
        defer { try? FileManager.default.removeItem(atPath: kubeconfigPath) }

        // kubeconfig without kanata-dev
        let initial = rmMakeKubeconfig(
            clusters: [rmClusterEntry(name: "kind", server: "https://127.0.0.1:6443")],
            users: [rmUserEntry(name: "kind-admin")],
            contexts: [rmContextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin")],
            currentContext: "kind-kind"
        )
        try rmWriteYAML(initial, to: kubeconfigPath)

        // Remove operation targeting a non-existent entry
        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        let result = try rmLoadYAML(kubeconfigPath)

        // kind entries are preserved
        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames == ["kind"], "kind cluster changed: \(clusterNames)")

        let userNames = (result["users"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(userNames == ["kind-admin"], "kind-admin changed: \(userNames)")

        let contextNames = (result["contexts"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(contextNames == ["kind-kind"], "kind-kind context changed: \(contextNames)")

        let cc = result["current-context"] as? String
        #expect(cc == "kind-kind", "current-context changed: \(String(describing: cc))")
    }

    @Test("(c-2) calling removeCluster twice with the same arguments does not error (idempotent)")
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

        // First remove
        try KubeconfigMerger.removeCluster(
            contextName: "kanata-dev",
            clusterName: "kanata-dev",
            userName: "kanata-dev-admin",
            from: kubeconfigPath,
            logger: logger
        )

        // Second remove: entry no longer exists → no-op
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
        #expect(clusterNames == ["kind"], "kind cluster changed after second remove: \(clusterNames)")
    }

    // MARK: - (d) No-op when the file does not exist

    @Test("(d) no error and no file creation when the file does not exist")
    func noopWhenFileAbsent() throws {
        let kubeconfigPath = rmTmpFile(suffix: "-remove-d-missing")
        // File is intentionally not created

        #expect(throws: Never.self) {
            try KubeconfigMerger.removeCluster(
                contextName: "kanata-dev",
                clusterName: "kanata-dev",
                userName: "kanata-dev-admin",
                from: kubeconfigPath,
                logger: logger
            )
        }

        // Verify no file was created
        #expect(
            !FileManager.default.fileExists(atPath: kubeconfigPath),
            "removeCluster created a file even though none existed"
        )
    }

    // MARK: - Permission check

    @Test("File permission is 0600 after removal")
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
        #expect(perm == 0o600, "Permission after removal is not 0600: \(String(format: "%04o", perm ?? 0))")
    }
}
