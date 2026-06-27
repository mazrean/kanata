// Tests/ClusterManagerTests/ClusterRegistryTests.swift

import Foundation
import Testing

@testable import ClusterManager

// MARK: - Helpers

private func makeDescriptor(
    name: String,
    subnet: String = "192.168.100.0",
    kubeletPort: Int = 10250
) throws -> ClusterDescriptor {
    let paths = try ClusterPaths(name: name, home: "/tmp")
    return ClusterDescriptor(
        name: name,
        subnet: subnet,
        kubeletPort: kubeletPort,
        contextName: paths.contextName,
        nodeLabel: paths.nodeLabel,
        stateDir: paths.stateDir,
        createdAt: Date(timeIntervalSince1970: 0),
        status: .creating
    )
}

private func makeTempRoot() -> String {
    let dir = NSTemporaryDirectory() + "ClusterRegistryTests-\(UUID().uuidString)"
    return dir
}

@Suite("ClusterRegistry")
struct ClusterRegistryTests {

    // MARK: - add / get

    @Test("add → get returns the same ClusterDescriptor")
    func addAndGet() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let descriptor = try makeDescriptor(name: "dev")

        try await registry.add(descriptor)

        let fetched = try await registry.get(name: "dev")
        #expect(fetched != nil)
        #expect(fetched?.name == "dev")
        #expect(fetched?.subnet == "192.168.100.0")
        #expect(fetched?.kubeletPort == 10250)
        #expect(fetched?.status == .creating)
    }

    @Test("get for a nonexistent cluster returns nil")
    func getMissing() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let result = try await registry.get(name: "nonexistent")
        #expect(result == nil)
    }

    // MARK: - alreadyExists

    @Test("adding the same name twice produces an alreadyExists error")
    func addTwiceAlreadyExists() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let descriptor = try makeDescriptor(name: "dev")
        try await registry.add(descriptor)

        await #expect(throws: ClusterRegistryError.self) {
            try await registry.add(descriptor)
        }
    }

    // MARK: - remove

    @Test("get returns nil after remove")
    func removeAndGet() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let descriptor = try makeDescriptor(name: "dev")
        try await registry.add(descriptor)
        try await registry.remove(name: "dev")

        let result = try await registry.get(name: "dev")
        #expect(result == nil)
    }

    @Test("remove for a nonexistent cluster is a notFound error")
    func removeMissingNotFound() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)

        await #expect(throws: ClusterRegistryError.self) {
            try await registry.remove(name: "ghost")
        }
    }

    // MARK: - list

    @Test("list returns empty array for an empty clustersRoot")
    func listEmpty() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let all = try await registry.list()
        #expect(all.isEmpty)
    }

    @Test("list returns empty array when clustersRoot does not exist")
    func listNonexistentRoot() async throws {
        let registry = ClusterRegistry(clustersRoot: "/tmp/no-such-dir-\(UUID().uuidString)")
        let all = try await registry.list()
        #expect(all.isEmpty)
    }

    @Test("list returns all clusters after adding multiple clusters")
    func listMultiple() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let devDescriptor = try makeDescriptor(name: "dev", subnet: "192.168.100.0", kubeletPort: 10250)
        let stagingDescriptor = try makeDescriptor(name: "staging", subnet: "192.168.101.0", kubeletPort: 10251)
        let ciDescriptor = try makeDescriptor(name: "ci", subnet: "192.168.102.0", kubeletPort: 10252)
        try await registry.add(devDescriptor)
        try await registry.add(stagingDescriptor)
        try await registry.add(ciDescriptor)

        let all = try await registry.list()
        let names = Set(all.map(\.name))
        #expect(names == ["dev", "staging", "ci"])
    }

    // MARK: - update

    @Test("update changes status")
    func updateStatus() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        var descriptor = try makeDescriptor(name: "dev")
        try await registry.add(descriptor)

        descriptor.status = .running
        try await registry.update(descriptor)

        let fetched = try await registry.get(name: "dev")
        #expect(fetched?.status == .running)
    }

    @Test("update can overwrite subnet")
    func updateSubnet() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        var descriptor = try makeDescriptor(name: "dev", subnet: "192.168.100.0")
        try await registry.add(descriptor)

        descriptor.subnet = "192.168.105.0"
        try await registry.update(descriptor)

        let fetched = try await registry.get(name: "dev")
        #expect(fetched?.subnet == "192.168.105.0")
    }

    @Test("update for a nonexistent cluster is a notFound error")
    func updateMissingNotFound() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let descriptor = try makeDescriptor(name: "ghost")

        await #expect(throws: ClusterRegistryError.self) {
            try await registry.update(descriptor)
        }
    }
}
