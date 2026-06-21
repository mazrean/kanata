// KubeconfigMergerTests — KubeconfigMerger unit tests
//
// Coverage:
//   - After merging into a kubeconfig that contains existing contexts:
//     (a) existing entries are preserved
//     (b) current-context is unchanged
//     (c) kanata cluster/user/context are added
//     (d) merging twice does not produce duplicates (idempotent)
//   - Edge cases: empty file / missing file / absent current-context
//
// Test framework: Swift Testing (import Testing, @Suite/@Test/#expect)
// Style: follows Tests/ControlPlaneTests/ControlPlaneStaticPodsTests.swift

import ControlPlane
import Foundation
import Logging
import Testing
import Yams

// MARK: - Helpers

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

/// Minimal kubeconfig object for tests.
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

// MARK: - Basic merge tests

@Suite("KubeconfigMerger.mergeNonDestructive — basic merge")
struct KubeconfigMergerBasicTests {
    private let logger = Logger(label: "test.kubeconfig.merge")

    @Test("(a) existing entries are preserved")
    func existingEntriesPreserved() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile()
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        // Existing kubeconfig (kind cluster)
        let existing = makeKubeconfig(
            clusters: [clusterEntry(name: "kind", server: "https://127.0.0.1:6443")],
            users: [userEntry(name: "kind-admin")],
            contexts: [contextEntry(name: "kind-kind", cluster: "kind", user: "kind-admin")],
            currentContext: "kind-kind"
        )
        try writeYAML(existing, to: userKubeconfig)

        // Admin kubeconfig (kanata cluster)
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
        #expect(clusterNames.contains("kind"), "Existing kind cluster was removed")
        #expect(clusterNames.contains("kanata"), "kanata cluster was not added")

        let users = result["users"] as? [[String: Any]] ?? []
        let userNames = users.compactMap { $0["name"] as? String }
        #expect(userNames.contains("kind-admin"), "Existing kind-admin was removed")
        #expect(userNames.contains("kanata-admin"), "kanata-admin was not added")

        let contexts = result["contexts"] as? [[String: Any]] ?? []
        let contextNames = contexts.compactMap { $0["name"] as? String }
        #expect(contextNames.contains("kind-kind"), "Existing kind-kind context was removed")
        #expect(contextNames.contains("kanata"), "kanata context was not added")
    }

    @Test("(b) current-context is unchanged")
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
        #expect(cc == "kind-kind", "current-context changed: \(String(describing: cc))")
    }

    @Test("(c) kanata cluster/user/context are added")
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

        #expect(clusterNames.contains("kanata"), "kanata cluster was not added")
        #expect(userNames.contains("kanata-admin"), "kanata-admin was not added")
        #expect(contextNames.contains("kanata"), "kanata context was not added")
    }

    @Test("(d) merging twice does not produce duplicates (idempotent)")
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

        // First merge
        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        // Second merge
        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: adminKubeconfig,
            into: userKubeconfig,
            logger: logger
        )

        let result = try loadYAML(userKubeconfig)
        let clusters = result["clusters"] as? [[String: Any]] ?? []
        let kanataCount = clusters.filter { ($0["name"] as? String) == "kanata" }.count
        #expect(kanataCount == 1, "kanata cluster is duplicated: \(kanataCount) entries")

        let users = result["users"] as? [[String: Any]] ?? []
        let kanataAdminCount = users.filter { ($0["name"] as? String) == "kanata-admin" }.count
        #expect(kanataAdminCount == 1, "kanata-admin is duplicated: \(kanataAdminCount) entries")

        let contexts = result["contexts"] as? [[String: Any]] ?? []
        let kanataCtxCount = contexts.filter { ($0["name"] as? String) == "kanata" }.count
        #expect(kanataCtxCount == 1, "kanata context is duplicated: \(kanataCtxCount) entries")
    }
}

// MARK: - Edge case tests

@Suite("KubeconfigMerger.mergeNonDestructive — edge cases")
struct KubeconfigMergerEdgeCaseTests {
    private let logger = Logger(label: "test.kubeconfig.edge")

    @Test("Missing file: userKubeconfigPath is created when it does not exist")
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

        #expect(FileManager.default.fileExists(atPath: userKubeconfig), "userKubeconfigPath was not created")
        let result = try loadYAML(userKubeconfig)
        let clusterNames = (result["clusters"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(clusterNames.contains("kanata"), "Newly created file does not contain kanata cluster")
    }

    @Test("Empty file: no error when userKubeconfigPath is empty")
    func emptyFileHandled() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile(suffix: "-admin")
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        // Create an empty file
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
        #expect(clusterNames.contains("kanata"), "kanata cluster is missing after merging into an empty file")
    }

    @Test("No current-context: current-context remains absent after merge when userKubeconfig has none")
    func currentContextAbsentRemainsAbsent() throws {
        let userKubeconfig = tmpFile()
        let adminKubeconfig = tmpFile(suffix: "-admin")
        defer {
            try? FileManager.default.removeItem(atPath: userKubeconfig)
            try? FileManager.default.removeItem(atPath: adminKubeconfig)
        }

        // kubeconfig with no current-context key
        let existing = makeKubeconfig(
            clusters: [clusterEntry(name: "other", server: "https://1.2.3.4:6443")],
            users: [userEntry(name: "other-admin")],
            contexts: [contextEntry(name: "other", cluster: "other", user: "other-admin")]
            // currentContext: nil — key is intentionally omitted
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
        // current-context should remain unset (nil)
        // Design contract: current-context is never modified; if it was nil, it stays nil.
        let cc = result["current-context"]
        #expect(cc == nil, "current-context was set after merging without an existing current-context: \(String(describing: cc))")
    }

    @Test("Permission: userKubeconfigPath is 0600 after merge")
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
        #expect(perm == 0o600, "Permission after merge is not 0600: \(String(format: "%04o", perm ?? 0))")
    }
}
