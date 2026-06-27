// Tests/StorageControllerTests/EtcdDescriptiveObjectsApplierTests.swift
//
// Unit tests for EtcdDescriptiveObjectsApplier.
//
// These tests exercise the pure object-construction logic (buildPV / buildPVC) and the
// idempotency paths (create-or-ignore-if-exists) using in-process fakes — no API server
// is required.

import Foundation
import Logging
import SwiftkubeClient
import SwiftkubeModel
import Testing

@testable import StorageController

// MARK: - Fakes

/// Fake K8sPVClient that records create/get calls and can be pre-seeded.
private final class FakeEtcdPVClient: K8sPVClient, @unchecked Sendable {
    var existingPVs: [String: core.v1.PersistentVolume] = [:]
    var createdPVs: [core.v1.PersistentVolume] = []

    func getPV(name: String) async throws -> core.v1.PersistentVolume {
        if let pv = existingPVs[name] { return pv }
        throw SwiftkubeClientError.statusError(meta.v1.Status(code: 404, message: "not found"))
    }

    func createPV(_ pv: core.v1.PersistentVolume) async throws -> core.v1.PersistentVolume {
        createdPVs.append(pv)
        existingPVs[pv.metadata?.name ?? ""] = pv
        return pv
    }

    func deletePV(name: String) async throws {
        existingPVs.removeValue(forKey: name)
    }
}

/// Fake K8sPVCCreateClient that records create/get calls and can be pre-seeded.
private final class FakeEtcdPVCClient: K8sPVCCreateClient, @unchecked Sendable {
    // keyed by "namespace/name"
    var existingPVCs: [String: core.v1.PersistentVolumeClaim] = [:]
    var createdPVCs: [core.v1.PersistentVolumeClaim] = []

    func getPVC(namespace: String, name: String) async throws -> core.v1.PersistentVolumeClaim {
        let key = "\(namespace)/\(name)"
        if let pvc = existingPVCs[key] { return pvc }
        throw SwiftkubeClientError.statusError(meta.v1.Status(code: 404, message: "not found"))
    }

    func createPVC(
        namespace: String,
        _ pvc: core.v1.PersistentVolumeClaim
    ) async throws -> core.v1.PersistentVolumeClaim {
        let key = "\(namespace)/\(pvc.metadata?.name ?? "")"
        createdPVCs.append(pvc)
        existingPVCs[key] = pvc
        return pvc
    }
}

private func makeLogger() -> Logger { Logger(label: "test.etcd-descriptive") }
private let testEtcdDir = "/var/lib/kanata/test-cluster/etcd-data"

// MARK: - Object construction tests

@Suite("EtcdDescriptiveObjectsApplier — object construction")
struct EtcdDescriptiveObjectsApplierConstructionTests {

    private func makeApplier() -> EtcdDescriptiveObjectsApplier {
        EtcdDescriptiveObjectsApplier(
            pvClient: FakeEtcdPVClient(),
            pvcClient: FakeEtcdPVCClient(),
            etcdDataDir: testEtcdDir,
            logger: makeLogger()
        )
    }

    @Test("PV name is 'etcd-data'")
    func pvName() async {
        let applier = makeApplier()
        let pv = await applier.buildPV()
        #expect(pv.metadata?.name == "etcd-data")
    }

    @Test("PV capacity is 2Gi")
    func pvCapacity() async {
        let applier = makeApplier()
        let pv = await applier.buildPV()
        let storage: Quantity? = pv.spec?.capacity?["storage"]
        #expect(storage != nil)
        // getOriginalValue() returns the exact string the Quantity was created from.
        #expect(storage?.getOriginalValue() == "2Gi")
    }

    @Test("PV accessModes contains ReadWriteOnce")
    func pvAccessModes() async {
        let applier = makeApplier()
        let pv = await applier.buildPV()
        #expect(pv.spec?.accessModes?.contains("ReadWriteOnce") == true)
    }

    @Test("PV reclaimPolicy is Retain")
    func pvReclaimPolicy() async {
        let applier = makeApplier()
        let pv = await applier.buildPV()
        #expect(pv.spec?.persistentVolumeReclaimPolicy == "Retain")
    }

    @Test("PV storageClassName is 'standard'")
    func pvStorageClassName() async {
        let applier = makeApplier()
        let pv = await applier.buildPV()
        #expect(pv.spec?.storageClassName == "standard")
    }

    @Test("PV hostPath matches injected etcdDataDir")
    func pvHostPath() async {
        let applier = makeApplier()
        let pv = await applier.buildPV()
        #expect(pv.spec?.hostPath?.path == testEtcdDir)
    }

    @Test("PV claimRef points at kube-system/etcd-data")
    func pvClaimRef() async {
        let applier = makeApplier()
        let pv = await applier.buildPV()
        let claimRef = pv.spec?.claimRef
        #expect(claimRef?.name == "etcd-data")
        #expect(claimRef?.namespace == "kube-system")
        #expect(claimRef?.kind == "PersistentVolumeClaim")
        #expect(claimRef?.apiVersion == "v1")
    }

    @Test("PVC name and namespace")
    func pvcIdentity() async {
        let applier = makeApplier()
        let pvc = await applier.buildPVC()
        #expect(pvc.metadata?.name == "etcd-data")
        #expect(pvc.metadata?.namespace == "kube-system")
    }

    @Test("PVC storageClassName is 'standard'")
    func pvcStorageClassName() async {
        let applier = makeApplier()
        let pvc = await applier.buildPVC()
        #expect(pvc.spec?.storageClassName == "standard")
    }

    @Test("PVC volumeName is 'etcd-data' for pre-binding")
    func pvcVolumeName() async {
        let applier = makeApplier()
        let pvc = await applier.buildPVC()
        #expect(pvc.spec?.volumeName == "etcd-data")
    }

    @Test("PVC accessModes contains ReadWriteOnce")
    func pvcAccessModes() async {
        let applier = makeApplier()
        let pvc = await applier.buildPVC()
        #expect(pvc.spec?.accessModes?.contains("ReadWriteOnce") == true)
    }

    @Test("PVC storage request is 2Gi")
    func pvcStorageRequest() async {
        let applier = makeApplier()
        let pvc = await applier.buildPVC()
        let storage: Quantity? = pvc.spec?.resources?.requests?["storage"]
        #expect(storage != nil)
        // getOriginalValue() returns the exact string the Quantity was created from.
        #expect(storage?.getOriginalValue() == "2Gi")
    }
}

// MARK: - Idempotency tests

@Suite("EtcdDescriptiveObjectsApplier — idempotency")
struct EtcdDescriptiveObjectsApplierIdempotencyTests {

    @Test("apply() creates PV and PVC when neither exists")
    func createsBothObjects() async throws {
        let pvClient = FakeEtcdPVClient()
        let pvcClient = FakeEtcdPVCClient()
        let applier = EtcdDescriptiveObjectsApplier(
            pvClient: pvClient,
            pvcClient: pvcClient,
            etcdDataDir: testEtcdDir,
            logger: makeLogger()
        )

        try await applier.apply()

        #expect(pvClient.createdPVs.count == 1)
        #expect(pvClient.createdPVs[0].metadata?.name == "etcd-data")
        #expect(pvcClient.createdPVCs.count == 1)
        #expect(pvcClient.createdPVCs[0].metadata?.name == "etcd-data")
    }

    @Test("apply() is idempotent when PV already exists")
    func idempotentWhenPVExists() async throws {
        let pvClient = FakeEtcdPVClient()
        let pvcClient = FakeEtcdPVCClient()

        // Pre-seed PV.
        let existingPV = core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(name: "etcd-data")
        )
        pvClient.existingPVs["etcd-data"] = existingPV

        let applier = EtcdDescriptiveObjectsApplier(
            pvClient: pvClient,
            pvcClient: pvcClient,
            etcdDataDir: testEtcdDir,
            logger: makeLogger()
        )

        try await applier.apply()

        // PV must not be re-created.
        #expect(pvClient.createdPVs.isEmpty)
        // PVC should still be created.
        #expect(pvcClient.createdPVCs.count == 1)
    }

    @Test("apply() is idempotent when both objects already exist")
    func idempotentWhenBothExist() async throws {
        let pvClient = FakeEtcdPVClient()
        let pvcClient = FakeEtcdPVCClient()

        // Pre-seed both objects.
        pvClient.existingPVs["etcd-data"] = core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(name: "etcd-data")
        )
        pvcClient.existingPVCs["kube-system/etcd-data"] = core.v1.PersistentVolumeClaim(
            metadata: meta.v1.ObjectMeta(name: "etcd-data", namespace: "kube-system")
        )

        let applier = EtcdDescriptiveObjectsApplier(
            pvClient: pvClient,
            pvcClient: pvcClient,
            etcdDataDir: testEtcdDir,
            logger: makeLogger()
        )

        try await applier.apply()

        #expect(pvClient.createdPVs.isEmpty)
        #expect(pvcClient.createdPVCs.isEmpty)
    }
}
