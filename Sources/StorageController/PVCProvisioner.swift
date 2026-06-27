// Sources/StorageController/PVCProvisioner.swift
//
// Dynamic host-path provisioner for the "standard" StorageClass.
//
// Responsibilities:
//   - Watch all PersistentVolumeClaims cluster-wide via PVCInformer.
//   - For each Pending PVC that targets the "standard" StorageClass (or has an empty
//     storageClassName when the class is annotated as default), and has no volumeName
//     already set, provision a backing directory on the host and create a PV that
//     pre-binds to the PVC via spec.claimRef.
//   - Idempotent: skip if a PV with the computed name already exists.
//   - On PVC deletion: if the bound PV's reclaimPolicy is "Delete", delete the PV
//     object and remove the backing directory; if "Retain", leave both untouched.
//
// Dependencies injected at init:
//   - pvcClient:        K8sPVCClient (list + watch)
//   - pvClient:         K8sPVClient (get + create + delete cluster-scoped PVs)
//   - rawRestClient:    RawRestClient (PATCH PVC status to Bound)
//   - hostPathResolver: (String) -> String   pvName → absolute host directory path
//   - logger:           Logger
//
// The wiring agent (run-node) creates an instance as:
//   PVCProvisioner(
//       pvcClient: kubernetesClient,
//       pvClient:  kubernetesClient,
//       rawRestClient: rawRestClient,
//       hostPathResolver: { pvName in clusterPaths.dynamicPVDir(pvName: pvName) },
//       logger: logger
//   )
// and starts it with:
//   Task { await provisioner.run() }

import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - K8sPVClient

/// Protocol abstracting PersistentVolume operations via SwiftkubeClient.
public protocol K8sPVClient: Sendable {
    /// Gets a cluster-scoped PV by name. Throws SwiftkubeClientError.statusError(404) if absent.
    func getPV(name: String) async throws -> core.v1.PersistentVolume
    /// Creates a cluster-scoped PV.
    func createPV(_ pv: core.v1.PersistentVolume) async throws -> core.v1.PersistentVolume
    /// Deletes a cluster-scoped PV by name.
    func deletePV(name: String) async throws
}

// MARK: - KubernetesClient adapter

extension KubernetesClient: K8sPVClient {
    public func getPV(name: String) async throws -> core.v1.PersistentVolume {
        try await persistentVolumes.get(name: name)
    }

    public func createPV(_ pv: core.v1.PersistentVolume) async throws -> core.v1.PersistentVolume {
        try await persistentVolumes.create(pv)
    }

    public func deletePV(name: String) async throws {
        do {
            try await persistentVolumes.delete(
                name: name,
                options: meta.v1.DeleteOptions(gracePeriodSeconds: 0)
            )
        } catch let error as SwiftkubeClientError {
            if case .statusError(let status) = error, status.code == 404 { return }
            throw error
        }
    }
}

// MARK: - StorageClass name constant

/// The single StorageClass name this provisioner serves.
public let storageClassNameStandard = "standard"

// MARK: - PVCProvisioner

/// In-process dynamic provisioner for the `standard` StorageClass.
///
/// Call `run()` inside a Task to start the control loop:
/// ```swift
/// Task { await provisioner.run() }
/// ```
public actor PVCProvisioner {

    // MARK: - Dependencies

    private let pvcClient: any K8sPVCClient
    private let pvClient: any K8sPVClient
    private let rawRestClient: any RawRestClient
    /// Resolves an absolute host directory path for a given PV name.
    /// Wiring: `{ pvName in clusterPaths.dynamicPVDir(pvName: pvName) }`
    private let hostPathResolver: @Sendable (String) -> String
    private let logger: Logger

    // MARK: - AsyncStream handles

    private let pvcStream: AsyncStream<PVCWatchEvent>
    private let pvcInformer: PVCInformer

    // MARK: - init

    /// - Parameters:
    ///   - pvcClient:        Client that provides list + watch for PVCs.
    ///   - pvClient:         Client that provides get / create / delete for cluster-scoped PVs.
    ///   - rawRestClient:    Raw REST client used to PATCH PVC status to Bound after PV creation.
    ///   - hostPathResolver: Closure mapping a PV name to an absolute host directory path.
    ///                       Called once per provisioned PV. The directory is created by the
    ///                       provisioner via FileManager before the PV object is written.
    ///                       Signature: `(pvName: String) -> String`
    ///   - logger:           Logger.
    public init(
        pvcClient: any K8sPVCClient,
        pvClient: any K8sPVClient,
        rawRestClient: any RawRestClient,
        hostPathResolver: @Sendable @escaping (String) -> String,
        logger: Logger
    ) {
        self.pvcClient = pvcClient
        self.pvClient = pvClient
        self.rawRestClient = rawRestClient
        self.hostPathResolver = hostPathResolver
        self.logger = logger

        var continuation: AsyncStream<PVCWatchEvent>.Continuation!
        let stream = AsyncStream<PVCWatchEvent> { continuation = $0 }
        self.pvcStream = stream

        self.pvcInformer = PVCInformer(
            pvcClient: pvcClient,
            logger: logger,
            eventContinuation: continuation
        )
    }

    // MARK: - Public API

    /// Starts the provisioner control loop. Runs until the Task is cancelled.
    public func run() async {
        logger.info("PVCProvisioner: starting")

        await withTaskGroup(of: Void.self) { group in
            // Child task 1: PVCInformer list+watch loop
            group.addTask { [self] in
                await pvcInformer.run()
            }
            // Child task 2: event-driven reconcile loop
            group.addTask { [self] in
                await eventLoop()
            }
        }

        logger.info("PVCProvisioner: stopped")
    }

    // MARK: - Private: event loop

    private func eventLoop() async {
        for await event in pvcStream {
            if Task.isCancelled { break }
            await handleEvent(event)
        }
    }

    private func handleEvent(_ event: PVCWatchEvent) async {
        switch event {
        case .added(let pvc):
            await reconcileAdded(pvc)
        case .modified(let pvc):
            await reconcileModified(pvc)
        case .deleted(let pvc):
            await reconcileDeleted(pvc)
        }
    }

    // MARK: - Private: reconcile handlers

    /// PVC added: provision a PV if the claim is eligible.
    private func reconcileAdded(_ pvc: core.v1.PersistentVolumeClaim) async {
        guard isEligibleForProvisioning(pvc) else { return }
        await provision(pvc)
    }

    /// PVC modified: re-evaluate if it became eligible (e.g. storageClass set, status cleared).
    private func reconcileModified(_ pvc: core.v1.PersistentVolumeClaim) async {
        guard isEligibleForProvisioning(pvc) else { return }
        await provision(pvc)
    }

    /// PVC deleted: if a bound PV exists with reclaimPolicy=Delete, clean up.
    private func reconcileDeleted(_ pvc: core.v1.PersistentVolumeClaim) async {
        // Only act when the PVC had a bound PV that we likely provisioned.
        guard
            let uid = pvc.metadata?.uid,
            let volumeName = pvc.spec?.volumeName,
            !volumeName.isEmpty
        else { return }

        let pvName = Self.pvName(for: uid)
        // Only manage PVs we provisioned (name matches our naming convention).
        guard volumeName == pvName else { return }

        await cleanupPV(pvName: pvName)
    }

    // MARK: - Private: provisioning logic

    /// Returns true if this PVC should be provisioned by us.
    ///
    /// Criteria:
    ///  - phase is Pending (or absent, treated as Pending before the scheduler sets it)
    ///  - storageClassName is "standard" or empty (defaulted to the annotated default class)
    ///  - spec.volumeName is not yet set (not already bound)
    private func isEligibleForProvisioning(_ pvc: core.v1.PersistentVolumeClaim) -> Bool {
        // Reject if already bound to a volume.
        guard pvc.spec?.volumeName == nil || pvc.spec?.volumeName?.isEmpty == true else { return false }

        // Only process Pending claims (or claims with no phase yet).
        let phase = pvc.status?.phase ?? "Pending"
        guard phase == "Pending" else { return false }

        // Match storageClassName == "standard" or storageClassName is nil/empty
        // (empty means "use the cluster default", and this provisioner is the default).
        let scName = pvc.spec?.storageClassName ?? ""
        guard scName == storageClassNameStandard || scName.isEmpty else { return false }

        return true
    }

    /// Provisions a PV for the given eligible PVC.
    private func provision(_ pvc: core.v1.PersistentVolumeClaim) async {
        guard let uid = pvc.metadata?.uid else {
            logger.warning(
                "PVCProvisioner: PVC has no UID, skipping",
                metadata: [
                    "namespace": .string(pvc.metadata?.namespace ?? ""),
                    "name": .string(pvc.metadata?.name ?? ""),
                ])
            return
        }

        let pvName = Self.pvName(for: uid)
        let ns = pvc.metadata?.namespace ?? "default"
        let name = pvc.metadata?.name ?? ""

        logger.info(
            "PVCProvisioner: provisioning PV",
            metadata: [
                "pvName": .string(pvName),
                "pvcNamespace": .string(ns),
                "pvcName": .string(name),
            ])

        // Idempotency: skip if the PV already exists.
        do {
            _ = try await pvClient.getPV(name: pvName)
            logger.debug(
                "PVCProvisioner: PV already exists, skipping",
                metadata: ["pvName": .string(pvName)])
            return
        } catch let error as SwiftkubeClientError {
            if case .statusError(let status) = error, status.code == 404 {
                // Expected: PV does not exist yet. Continue provisioning.
            } else {
                logger.error(
                    "PVCProvisioner: error checking PV existence",
                    metadata: ["pvName": .string(pvName), "error": .string("\(error)")])
                return
            }
        } catch {
            logger.error(
                "PVCProvisioner: error checking PV existence",
                metadata: ["pvName": .string(pvName), "error": .string("\(error)")])
            return
        }

        // Compute the host path and create the backing directory.
        let hostDir = hostPathResolver(pvName)
        do {
            try FileManager.default.createDirectory(
                atPath: hostDir,
                withIntermediateDirectories: true,
                attributes: nil
            )
        } catch {
            logger.error(
                "PVCProvisioner: failed to create host directory",
                metadata: ["path": .string(hostDir), "error": .string("\(error)")])
            return
        }

        // Determine capacity from the PVC's storage request; default to "1Gi".
        let capacity = Self.capacityFrom(pvc: pvc)

        // Determine reclaimPolicy; default to "Delete" for dynamic provisioning.
        let reclaimPolicy = Self.reclaimPolicyFrom(pvc: pvc)

        // Build the PV object.
        let pv = buildPV(
            pvName: pvName,
            hostDir: hostDir,
            capacity: capacity,
            accessModes: pvc.spec?.accessModes ?? ["ReadWriteOnce"],
            reclaimPolicy: reclaimPolicy,
            storageClassName: pvc.spec?.storageClassName ?? storageClassNameStandard,
            pvcName: name,
            pvcNamespace: ns,
            pvcUID: uid
        )

        // Create the PV object on the API server.
        do {
            _ = try await pvClient.createPV(pv)
            logger.info(
                "PVCProvisioner: PV created",
                metadata: [
                    "pvName": .string(pvName),
                    "hostDir": .string(hostDir),
                    "capacity": .string(capacity),
                    "reclaimPolicy": .string(reclaimPolicy),
                ])
        } catch {
            logger.error(
                "PVCProvisioner: failed to create PV",
                metadata: ["pvName": .string(pvName), "error": .string("\(error)")])
            // Clean up the directory we just created if PV creation fails.
            try? FileManager.default.removeItem(atPath: hostDir)
            return
        }
    }

    /// Cleans up a PV and its backing directory when the bound PVC is deleted.
    private func cleanupPV(pvName: String) async {
        // Fetch the PV to check the reclaim policy.
        let pv: core.v1.PersistentVolume
        do {
            pv = try await pvClient.getPV(name: pvName)
        } catch let error as SwiftkubeClientError {
            if case .statusError(let status) = error, status.code == 404 {
                // PV already gone; nothing to do.
                logger.debug(
                    "PVCProvisioner: PV already absent on PVC delete",
                    metadata: ["pvName": .string(pvName)])
                return
            }
            logger.error(
                "PVCProvisioner: failed to fetch PV during cleanup",
                metadata: ["pvName": .string(pvName), "error": .string("\(error)")])
            return
        } catch {
            logger.error(
                "PVCProvisioner: failed to fetch PV during cleanup",
                metadata: ["pvName": .string(pvName), "error": .string("\(error)")])
            return
        }

        let reclaimPolicy = pv.spec?.persistentVolumeReclaimPolicy ?? "Delete"

        switch reclaimPolicy {
        case "Retain":
            logger.info(
                "PVCProvisioner: reclaimPolicy=Retain, leaving PV and host directory",
                metadata: ["pvName": .string(pvName)])
            return
        default:
            // Default is Delete for dynamically provisioned volumes.
            break
        }

        // Recover the host path from the PV spec before deleting the object.
        let hostDir = pv.spec?.hostPath?.path

        // Delete the PV object.
        do {
            try await pvClient.deletePV(name: pvName)
            logger.info(
                "PVCProvisioner: PV deleted",
                metadata: ["pvName": .string(pvName)])
        } catch {
            logger.error(
                "PVCProvisioner: failed to delete PV",
                metadata: ["pvName": .string(pvName), "error": .string("\(error)")])
        }

        // Remove the backing directory.
        if let dir = hostDir {
            do {
                try FileManager.default.removeItem(atPath: dir)
                logger.info(
                    "PVCProvisioner: host directory removed",
                    metadata: ["path": .string(dir)])
            } catch {
                logger.warning(
                    "PVCProvisioner: failed to remove host directory",
                    metadata: ["path": .string(dir), "error": .string("\(error)")])
            }
        }
    }

    // MARK: - Private: PV construction

    /// Builds a PersistentVolume that pre-binds to the given PVC.
    private func buildPV(
        pvName: String,
        hostDir: String,
        capacity: String,
        accessModes: [String],
        reclaimPolicy: String,
        storageClassName: String,
        pvcName: String,
        pvcNamespace: String,
        pvcUID: String
    ) -> core.v1.PersistentVolume {
        core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    "kanata.io/provisioned-by": "storagecontroller.kanata.io"
                ],
                name: pvName
            ),
            spec: core.v1.PersistentVolumeSpec(
                accessModes: accessModes,
                capacity: ["storage": Quantity(stringLiteral: capacity)],
                claimRef: core.v1.ObjectReference(
                    apiVersion: "v1",
                    kind: "PersistentVolumeClaim",
                    name: pvcName,
                    namespace: pvcNamespace,
                    uid: pvcUID
                ),
                hostPath: core.v1.HostPathVolumeSource(path: hostDir, type: "DirectoryOrCreate"),
                persistentVolumeReclaimPolicy: reclaimPolicy,
                storageClassName: storageClassName,
                volumeMode: "Filesystem"
            )
        )
    }

    // MARK: - Static helpers (testable pure functions)

    /// Derives the PV name from the PVC UID.
    ///
    /// Convention matches the Kubernetes external-provisioner pattern: "pvc-<uid>".
    public static func pvName(for pvcUID: String) -> String {
        "pvc-\(pvcUID)"
    }

    /// Extracts the storage request quantity string from a PVC.
    ///
    /// Returns `"1Gi"` when the PVC has no resource requests (safe default for
    /// dynamic provisioning when the user omits the resource block).
    public static func capacityFrom(pvc: core.v1.PersistentVolumeClaim) -> String {
        pvc.spec?.resources?.requests?["storage"]?.description ?? "1Gi"
    }

    /// Extracts the reclaim policy from a PVC annotation or defaults to `"Delete"`.
    ///
    /// Dynamic provisioners use `"Delete"` as the default reclaim policy (matching
    /// the upstream Kubernetes behaviour). Users can override to `"Retain"` via the
    /// `kanata.io/reclaim-policy` annotation on the PVC.
    public static func reclaimPolicyFrom(pvc: core.v1.PersistentVolumeClaim) -> String {
        pvc.metadata?.annotations?["kanata.io/reclaim-policy"] ?? "Delete"
    }
}
