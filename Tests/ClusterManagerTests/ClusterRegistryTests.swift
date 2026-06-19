// Tests/ClusterManagerTests/ClusterRegistryTests.swift

import Testing
import Foundation
@testable import ClusterManager

// MARK: - ヘルパー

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
        netdServiceName: paths.netdServiceName,
        netdLabel: paths.netdLabel,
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

    @Test("add → get で同一 ClusterDescriptor が取れる")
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

    @Test("存在しないクラスタの get は nil を返す")
    func getMissing() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let result = try await registry.get(name: "nonexistent")
        #expect(result == nil)
    }

    // MARK: - alreadyExists

    @Test("同名を2回 add すると alreadyExists エラー")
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

    @Test("remove 後に get は nil を返す")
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

    @Test("存在しないクラスタの remove は notFound エラー")
    func removeMissingNotFound() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)

        await #expect(throws: ClusterRegistryError.self) {
            try await registry.remove(name: "ghost")
        }
    }

    // MARK: - list

    @Test("空の clustersRoot で list は空配列")
    func listEmpty() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let all = try await registry.list()
        #expect(all.isEmpty)
    }

    @Test("clustersRoot 未作成で list は空配列")
    func listNonexistentRoot() async throws {
        let registry = ClusterRegistry(clustersRoot: "/tmp/no-such-dir-\(UUID().uuidString)")
        let all = try await registry.list()
        #expect(all.isEmpty)
    }

    @Test("複数クラスタを add すると list で全件取れる")
    func listMultiple() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let registry = ClusterRegistry(clustersRoot: root)
        let a = try makeDescriptor(name: "dev",     subnet: "192.168.100.0", kubeletPort: 10250)
        let b = try makeDescriptor(name: "staging", subnet: "192.168.101.0", kubeletPort: 10251)
        let c = try makeDescriptor(name: "ci",      subnet: "192.168.102.0", kubeletPort: 10252)
        try await registry.add(a)
        try await registry.add(b)
        try await registry.add(c)

        let all = try await registry.list()
        let names = Set(all.map(\.name))
        #expect(names == ["dev", "staging", "ci"])
    }

    // MARK: - update

    @Test("update で status が変わる")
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

    @Test("update で subnet を上書きできる")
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

    @Test("存在しないクラスタの update は notFound エラー")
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
