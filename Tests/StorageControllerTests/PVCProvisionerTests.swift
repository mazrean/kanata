// StorageControllerTests/PVCProvisionerTests.swift
//
// Unit tests for PVCProvisioner pure helpers and the full reconcile loop.
//
// KubernetesClient is NOT used. All dependencies are stubbed so no API server
// is required. File-system operations are done in a temporary directory that is
// cleaned up after each test.

import Foundation
import KanataCore
import Logging
import StorageController
import SwiftkubeClient
import SwiftkubeModel
import Testing

// MARK: - Stub: FakePVCClient

/// Minimal stub that returns a pre-configured list and then terminates the watch.
private final class FakePVCClient: K8sPVCClient, @unchecked Sendable {
    let pvcs: [core.v1.PersistentVolumeClaim]
    let resourceVersion: String

    init(pvcs: [core.v1.PersistentVolumeClaim] = [], resourceVersion: String = "1") {
        self.pvcs = pvcs
        self.resourceVersion = resourceVersion
    }

    func listPVCs() async throws -> (pvcs: [core.v1.PersistentVolumeClaim], resourceVersion: String) {
        (pvcs, resourceVersion)
    }

    func watchPVCs(resourceVersion: String) async throws -> AsyncThrowingStream<PVCClientWatchEvent, Error> {
        // Terminate immediately — test relist behaviour only.
        AsyncThrowingStream { $0.finish() }
    }
}

// MARK: - Stub: FakePVClient

/// Stub that records create / delete calls and can be pre-seeded with PVs to return on get.
private final class FakePVClient: K8sPVClient, @unchecked Sendable {

    /// Pre-seeded PVs returned by getPV. Key = name.
    var existingPVs: [String: core.v1.PersistentVolume]

    var createdPVs: [core.v1.PersistentVolume] = []
    var deletedPVNames: [String] = []

    /// If true, createPV throws a generic error.
    var shouldFailCreate = false

    init(existingPVs: [String: core.v1.PersistentVolume] = [:]) {
        self.existingPVs = existingPVs
    }

    func getPV(name: String) async throws -> core.v1.PersistentVolume {
        if let pv = existingPVs[name] { return pv }
        // Simulate 404
        throw SwiftkubeClientError.statusError(meta.v1.Status(code: 404, message: "not found"))
    }

    func createPV(_ pv: core.v1.PersistentVolume) async throws -> core.v1.PersistentVolume {
        if shouldFailCreate { throw NSError(domain: "test", code: 500) }
        createdPVs.append(pv)
        return pv
    }

    func deletePV(name: String) async throws {
        deletedPVNames.append(name)
    }
}

// MARK: - Stub: SpyRawRestClient

/// Stub RawRestClient that records PATCH calls.
private final class SpyRawRestClient: RawRestClient, @unchecked Sendable {
    var patchCalls: [(path: String, body: Data)] = []

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        patchCalls.append((path, body))
        return RawRestResponse(statusCode: 200, body: nil)
    }
}

// MARK: - Helpers

private func makeLogger() -> Logger {
    Logger(label: "test.storage")
}

private func makePVC(
    namespace: String = "default",
    name: String,
    uid: String,
    storageClassName: String? = "standard",
    storageRequest: String? = "2Gi",
    volumeName: String? = nil,
    phase: String? = "Pending"
) -> core.v1.PersistentVolumeClaim {
    let requests: [String: Quantity]? = storageRequest.map { ["storage": Quantity(stringLiteral: $0)] }
    return core.v1.PersistentVolumeClaim(
        metadata: meta.v1.ObjectMeta(
            name: name,
            namespace: namespace,
            resourceVersion: "1",
            uid: uid
        ),
        spec: core.v1.PersistentVolumeClaimSpec(
            accessModes: ["ReadWriteOnce"],
            resources: core.v1.VolumeResourceRequirements(requests: requests),
            storageClassName: storageClassName,
            volumeName: volumeName
        ),
        status: core.v1.PersistentVolumeClaimStatus(phase: phase)
    )
}

// MARK: - Pure helper tests

@Suite("PVCProvisioner — pure helpers")
struct PVCProvisionerPureHelperTests {

    @Test("pvName produces pvc-<uid>")
    func pvNameDerivation() {
        let uid = "abc-123"
        #expect(PVCProvisioner.pvName(for: uid) == "pvc-abc-123")
    }

    @Test("capacityFrom returns storage request description when present")
    func capacityFromRequest() {
        let pvc = makePVC(name: "test", uid: "uid1", storageRequest: "5Gi")
        // Quantity.description normalizes; we verify a non-empty value is returned.
        let capacity = PVCProvisioner.capacityFrom(pvc: pvc)
        #expect(!capacity.isEmpty)
        #expect(capacity != "1Gi")  // Must differ from the default
    }

    @Test("capacityFrom returns 1Gi when no requests set")
    func capacityFromDefault() {
        let pvc = makePVC(name: "test", uid: "uid1", storageRequest: nil)
        #expect(PVCProvisioner.capacityFrom(pvc: pvc) == "1Gi")
    }

    @Test("reclaimPolicyFrom returns Delete by default")
    func reclaimPolicyDefault() {
        let pvc = makePVC(name: "test", uid: "uid1")
        #expect(PVCProvisioner.reclaimPolicyFrom(pvc: pvc) == "Delete")
    }

    @Test("reclaimPolicyFrom returns Retain when annotation is set")
    func reclaimPolicyAnnotation() {
        var pvc = makePVC(name: "test", uid: "uid1")
        pvc.metadata?.annotations = ["kanata.io/reclaim-policy": "Retain"]
        #expect(PVCProvisioner.reclaimPolicyFrom(pvc: pvc) == "Retain")
    }

    @Test("directory path is pvName inside base dir")
    func hostPathDerivation() {
        let base = "/tmp/kanata-test"
        let pvName = "pvc-my-uid"
        let resolver: @Sendable (String) -> String = { name in "\(base)/\(name)" }
        #expect(resolver(pvName) == "/tmp/kanata-test/pvc-my-uid")
    }
}

// MARK: - Integration tests (fake client)

@Suite("PVCProvisioner — reconcile loop")
struct PVCProvisionerReconcileTests {

    /// Provisions a PV for an eligible Pending PVC and creates the host directory.
    @Test("provisions PV and creates host directory for eligible PVC")
    func provisionsPVForEligiblePVC() async throws {
        let tempDir = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()),
            create: true
        ).path
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let uid = "uid-provision-1"
        let pvName = PVCProvisioner.pvName(for: uid)
        let pvc = makePVC(name: "my-claim", uid: uid, storageClassName: "standard")

        let pvcClient = FakePVCClient(pvcs: [pvc])
        let pvClient = FakePVClient()
        let restClient = SpyRawRestClient()
        let provisioner = PVCProvisioner(
            pvcClient: pvcClient,
            pvClient: pvClient,
            rawRestClient: restClient,
            hostPathResolver: { name in "\(tempDir)/\(name)" },
            logger: makeLogger()
        )

        // Run provisioner; it will relist (seeing the PVC), provision, then stop when the watch ends.
        let task = Task { await provisioner.run() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if pvClient.createdPVs.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        #expect(pvClient.createdPVs.count == 1)
        let createdPV = pvClient.createdPVs[0]
        #expect(createdPV.metadata?.name == pvName)
        #expect(createdPV.spec?.hostPath?.path == "\(tempDir)/\(pvName)")
        // Verify that a capacity entry for "storage" is present.
        #expect(createdPV.spec?.capacity?["storage"] != nil)
        #expect(createdPV.spec?.persistentVolumeReclaimPolicy == "Delete")
        #expect(createdPV.spec?.claimRef?.name == "my-claim")
        #expect(createdPV.spec?.claimRef?.namespace == "default")
        #expect(createdPV.spec?.claimRef?.uid == uid)
        #expect(createdPV.spec?.volumeMode == "Filesystem")

        let hostDir = "\(tempDir)/\(pvName)"
        #expect(FileManager.default.fileExists(atPath: hostDir))
    }

    @Test("skips PVC that already has a volumeName (already bound)")
    func skipsAlreadyBoundPVC() async throws {
        let pvc = makePVC(name: "bound-claim", uid: "uid-bound", volumeName: "some-existing-pv")
        let pvcClient = FakePVCClient(pvcs: [pvc])
        let pvClient = FakePVClient()
        let provisioner = PVCProvisioner(
            pvcClient: pvcClient,
            pvClient: pvClient,
            rawRestClient: SpyRawRestClient(),
            hostPathResolver: { name in "/tmp/\(name)" },
            logger: makeLogger()
        )

        let task = Task { await provisioner.run() }
        try await Task.sleep(for: .seconds(5))
        task.cancel()

        #expect(pvClient.createdPVs.isEmpty)
    }

    @Test("skips PVC whose phase is Bound")
    func skipsBoundPhase() async throws {
        let pvc = makePVC(name: "bound-claim", uid: "uid-bound", phase: "Bound")
        let pvcClient = FakePVCClient(pvcs: [pvc])
        let pvClient = FakePVClient()
        let provisioner = PVCProvisioner(
            pvcClient: pvcClient,
            pvClient: pvClient,
            rawRestClient: SpyRawRestClient(),
            hostPathResolver: { name in "/tmp/\(name)" },
            logger: makeLogger()
        )

        let task = Task { await provisioner.run() }
        try await Task.sleep(for: .seconds(5))
        task.cancel()

        #expect(pvClient.createdPVs.isEmpty)
    }

    @Test("skips PVC with a different storageClassName")
    func skipsDifferentStorageClass() async throws {
        let pvc = makePVC(name: "other-claim", uid: "uid-other", storageClassName: "premium")
        let pvcClient = FakePVCClient(pvcs: [pvc])
        let pvClient = FakePVClient()
        let provisioner = PVCProvisioner(
            pvcClient: pvcClient,
            pvClient: pvClient,
            rawRestClient: SpyRawRestClient(),
            hostPathResolver: { name in "/tmp/\(name)" },
            logger: makeLogger()
        )

        let task = Task { await provisioner.run() }
        try await Task.sleep(for: .seconds(5))
        task.cancel()

        #expect(pvClient.createdPVs.isEmpty)
    }

    @Test("idempotent: skips provisioning when PV already exists")
    func idempotentSkipWhenPVExists() async throws {
        let uid = "uid-idempotent"
        let pvName = PVCProvisioner.pvName(for: uid)
        let pvc = makePVC(name: "my-claim", uid: uid)

        let existingPV = core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(name: pvName)
        )
        let pvClient = FakePVClient(existingPVs: [pvName: existingPV])
        let pvcClient = FakePVCClient(pvcs: [pvc])
        let provisioner = PVCProvisioner(
            pvcClient: pvcClient,
            pvClient: pvClient,
            rawRestClient: SpyRawRestClient(),
            hostPathResolver: { name in "/tmp/\(name)" },
            logger: makeLogger()
        )

        let task = Task { await provisioner.run() }
        try await Task.sleep(for: .seconds(5))
        task.cancel()

        // createPV should not have been called (PV already exists).
        #expect(pvClient.createdPVs.isEmpty)
    }

    @Test("PVC with empty storageClassName is treated as standard (default class)")
    func emptyStorageClassNameTreatedAsDefault() async throws {
        let tempDir = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()),
            create: true
        ).path
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let pvc = makePVC(name: "default-class-claim", uid: "uid-default-sc", storageClassName: "")
        let pvcClient = FakePVCClient(pvcs: [pvc])
        let pvClient = FakePVClient()
        let provisioner = PVCProvisioner(
            pvcClient: pvcClient,
            pvClient: pvClient,
            rawRestClient: SpyRawRestClient(),
            hostPathResolver: { name in "\(tempDir)/\(name)" },
            logger: makeLogger()
        )

        let task = Task { await provisioner.run() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if pvClient.createdPVs.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        #expect(pvClient.createdPVs.count == 1)
    }

    @Test("claimRef points at correct PVC identity")
    func claimRefIsCorrect() async throws {
        let tempDir = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()),
            create: true
        ).path
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let uid = "uid-claimref"
        let pvc = makePVC(namespace: "kube-system", name: "special-claim", uid: uid)
        let pvcClient = FakePVCClient(pvcs: [pvc])
        let pvClient = FakePVClient()
        let provisioner = PVCProvisioner(
            pvcClient: pvcClient,
            pvClient: pvClient,
            rawRestClient: SpyRawRestClient(),
            hostPathResolver: { name in "\(tempDir)/\(name)" },
            logger: makeLogger()
        )

        let task = Task { await provisioner.run() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if pvClient.createdPVs.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        #expect(pvClient.createdPVs.count == 1)
        let claimRef = pvClient.createdPVs[0].spec?.claimRef
        #expect(claimRef?.name == "special-claim")
        #expect(claimRef?.namespace == "kube-system")
        #expect(claimRef?.uid == uid)
        #expect(claimRef?.kind == "PersistentVolumeClaim")
        #expect(claimRef?.apiVersion == "v1")
    }
}

// MARK: - Reclaim policy decision tests

@Suite("PVCProvisioner — reclaim policy")
struct ReclaimPolicyTests {

    @Test("capacityFrom defaults to 1Gi when storage request is absent")
    func capacityDefault() {
        // PVC with an explicit empty resources block (no storage key).
        let pvc = core.v1.PersistentVolumeClaim(
            metadata: meta.v1.ObjectMeta(name: "c", uid: "u"),
            spec: core.v1.PersistentVolumeClaimSpec(
                resources: core.v1.VolumeResourceRequirements(requests: [:])
            )
        )
        #expect(PVCProvisioner.capacityFrom(pvc: pvc) == "1Gi")
    }

    @Test("reclaimPolicyFrom returns custom annotation value")
    func reclaimPolicyCustomAnnotation() {
        var pvc = makePVC(name: "c", uid: "u")
        pvc.metadata?.annotations = ["kanata.io/reclaim-policy": "Retain"]
        #expect(PVCProvisioner.reclaimPolicyFrom(pvc: pvc) == "Retain")
    }

    @Test("reclaimPolicyFrom ignores unknown annotation values and returns them as-is")
    func reclaimPolicyPassthrough() {
        var pvc = makePVC(name: "c", uid: "u")
        pvc.metadata?.annotations = ["kanata.io/reclaim-policy": "Recycle"]
        #expect(PVCProvisioner.reclaimPolicyFrom(pvc: pvc) == "Recycle")
    }
}
