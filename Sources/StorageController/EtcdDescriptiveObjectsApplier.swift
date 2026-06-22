// Sources/StorageController/EtcdDescriptiveObjectsApplier.swift
//
// Creates descriptive (observability-only) PersistentVolume and PersistentVolumeClaim
// objects that represent the etcd data directory managed directly by the control plane.
//
// Purpose:
//   - These objects are for observability only. They do NOT drive the host-path mount
//     used by the etcd static pod (which is wired directly in etcd.yaml).
//   - They make `kubectl get pv,pvc -A` show the backing directory and its capacity,
//     and cause the PV/PVC to appear as Bound in the standard tooling.
//   - Pre-binding is achieved by setting spec.claimRef on the PV and spec.volumeName on
//     the PVC, which is the standard Kubernetes mechanism for static pre-binding.
//
// Wiring (W2-G):
//   let applier = EtcdDescriptiveObjectsApplier(
//       pvClient: kubeClient,       // K8sPVClient (already defined in PVCProvisioner.swift)
//       pvcClient: kubeClient,      // K8sPVCCreateClient (defined below)
//       etcdDataDir: clusterPaths.etcdDataDir,
//       logger: logger
//   )
//   try await applier.apply()

import Foundation
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - K8sPVCCreateClient

/// Protocol abstracting the minimal PVC creation + get operations required by
/// `EtcdDescriptiveObjectsApplier`. Separate from `K8sPVCClient` (which owns list/watch)
/// to keep concerns isolated — this applier needs only get + create.
public protocol K8sPVCCreateClient: Sendable {
    /// Gets a PVC by namespace and name. Throws SwiftkubeClientError.statusError(404) when absent.
    func getPVC(namespace: String, name: String) async throws -> core.v1.PersistentVolumeClaim
    /// Creates a namespace-scoped PVC.
    func createPVC(
        namespace: String,
        _ pvc: core.v1.PersistentVolumeClaim
    ) async throws -> core.v1.PersistentVolumeClaim
}

// MARK: - KubernetesClient adapter

extension KubernetesClient: K8sPVCCreateClient {
    public func getPVC(namespace: String, name: String) async throws -> core.v1.PersistentVolumeClaim {
        try await persistentVolumeClaims.get(in: .namespace(namespace), name: name)
    }

    public func createPVC(
        namespace: String,
        _ pvc: core.v1.PersistentVolumeClaim
    ) async throws -> core.v1.PersistentVolumeClaim {
        try await persistentVolumeClaims.create(inNamespace: .namespace(namespace), pvc)
    }
}

// MARK: - EtcdDescriptiveObjectsApplier

/// Creates descriptive PV and PVC objects that represent the etcd data directory.
///
/// Both objects are idempotent (create-or-ignore-if-exists). The function retries
/// indefinitely on connection errors (with backoff) until the apiserver is reachable,
/// then returns once both objects are either newly created or already present.
///
/// Example (wiring agent):
/// ```swift
/// let applier = EtcdDescriptiveObjectsApplier(
///     pvClient: kubeClient,
///     pvcClient: kubeClient,
///     etcdDataDir: clusterPaths.etcdDataDir,
///     logger: logger
/// )
/// try await applier.apply()
/// ```
public actor EtcdDescriptiveObjectsApplier {

    // MARK: - Constants

    /// PV and PVC name for the etcd data directory.
    public static let objectName = "etcd-data"
    /// Namespace where the descriptive PVC lives.
    public static let namespace = "kube-system"
    /// Capacity advertised for the etcd backing directory.
    public static let capacity = "2Gi"

    // MARK: - Dependencies

    private let pvClient: any K8sPVClient
    private let pvcClient: any K8sPVCCreateClient
    private let etcdDataDir: String
    private let logger: Logger

    // MARK: - Retry parameters

    private let baseDelaySec: Double = 5
    private let maxDelaySec: Double = 30

    // MARK: - init

    /// - Parameters:
    ///   - pvClient:      Client that can get + create cluster-scoped PersistentVolumes.
    ///                    Use the `K8sPVClient` protocol defined in `PVCProvisioner.swift`.
    ///                    In production, pass the existing `KubernetesClient` instance.
    ///   - pvcClient:     Client that can get + create namespace-scoped PersistentVolumeClaims.
    ///                    In production, pass the existing `KubernetesClient` instance.
    ///   - etcdDataDir:   Absolute host path to the etcd data directory.
    ///                    Wiring: `clusterPaths.etcdDataDir`.
    ///   - logger:        Logger (label recommended: `"kanata.etcd-descriptive"`).
    public init(
        pvClient: any K8sPVClient,
        pvcClient: any K8sPVCCreateClient,
        etcdDataDir: String,
        logger: Logger
    ) {
        self.pvClient = pvClient
        self.pvcClient = pvcClient
        self.etcdDataDir = etcdDataDir
        self.logger = logger
    }

    // MARK: - Public API

    /// Creates the etcd-data PV and PVC when they are absent.
    ///
    /// Retries on connection errors (apiserver not yet reachable) with exponential backoff
    /// (5 s → 30 s cap). Returns as soon as both objects exist. Cancels cleanly when the
    /// enclosing Task is cancelled.
    ///
    /// - Throws: Never under normal circumstances (retries indefinitely on connectivity
    ///           errors). Propagates logic errors (e.g. unexpected 403 from the API server).
    public func apply() async throws {
        var failures = 0

        while !Task.isCancelled {
            do {
                try await applyOnce()
                return
            } catch {
                if Task.isCancelled { return }

                // If the error looks like a transient connection error (apiserver not up yet),
                // retry. For logic errors (4xx other than 404/409) propagate immediately.
                if isConnectivityError(error) {
                    failures += 1
                    let delay = min(baseDelaySec * pow(2.0, Double(failures - 1)), maxDelaySec)
                    logger.info(
                        "EtcdDescriptiveObjectsApplier: apiserver not reachable, will retry",
                        metadata: [
                            "attempt": .stringConvertible(failures),
                            "delaySeconds": .stringConvertible(Int(delay)),
                        ]
                    )
                    try? await Task.sleep(for: .seconds(Int(delay)))
                } else {
                    throw error
                }
            }
        }
    }

    // MARK: - Private

    /// One attempt: create PV then PVC, idempotently.
    private func applyOnce() async throws {
        try await applyPV()
        try await applyPVC()
    }

    private func applyPV() async throws {
        do {
            _ = try await pvClient.getPV(name: Self.objectName)
            logger.debug(
                "EtcdDescriptiveObjectsApplier: PV already exists",
                metadata: ["name": "\(Self.objectName)"]
            )
            return
        } catch let error as SwiftkubeClientError {
            if case .statusError(let status) = error, status.code == 404 {
                // Fall through to create.
            } else {
                throw error
            }
        }

        let pv = buildPV()
        do {
            _ = try await pvClient.createPV(pv)
            logger.info(
                "EtcdDescriptiveObjectsApplier: created etcd-data PV",
                metadata: [
                    "hostPath": .string(etcdDataDir),
                    "capacity": .string(Self.capacity),
                ]
            )
        } catch let error as SwiftkubeClientError {
            // 409: created concurrently; treat as success.
            if case .statusError(let status) = error, status.code == 409 {
                logger.debug("EtcdDescriptiveObjectsApplier: PV 409 conflict — already exists")
                return
            }
            throw error
        }
    }

    private func applyPVC() async throws {
        do {
            _ = try await pvcClient.getPVC(namespace: Self.namespace, name: Self.objectName)
            logger.debug(
                "EtcdDescriptiveObjectsApplier: PVC already exists",
                metadata: [
                    "namespace": "\(Self.namespace)",
                    "name": "\(Self.objectName)",
                ]
            )
            return
        } catch let error as SwiftkubeClientError {
            if case .statusError(let status) = error, status.code == 404 {
                // Fall through to create.
            } else {
                throw error
            }
        }

        let pvc = buildPVC()
        do {
            _ = try await pvcClient.createPVC(namespace: Self.namespace, pvc)
            logger.info(
                "EtcdDescriptiveObjectsApplier: created etcd-data PVC",
                metadata: [
                    "namespace": "\(Self.namespace)",
                    "capacity": .string(Self.capacity),
                ]
            )
        } catch let error as SwiftkubeClientError {
            // 409: created concurrently; treat as success.
            if case .statusError(let status) = error, status.code == 409 {
                logger.debug("EtcdDescriptiveObjectsApplier: PVC 409 conflict — already exists")
                return
            }
            throw error
        }
    }

    // MARK: - Object constructors (internal for testing)

    /// Builds the descriptive PersistentVolume.
    ///
    /// Pre-binding: `spec.claimRef` points at `kube-system/etcd-data`, which — combined
    /// with `spec.volumeName` on the PVC — causes the apiserver to mark the pair as Bound.
    func buildPV() -> core.v1.PersistentVolume {
        core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    "kanata.io/managed-by": "etcd-descriptive-objects-applier",
                ],
                name: Self.objectName
            ),
            spec: core.v1.PersistentVolumeSpec(
                accessModes: ["ReadWriteOnce"],
                capacity: ["storage": Quantity(stringLiteral: Self.capacity)],
                claimRef: core.v1.ObjectReference(
                    apiVersion: "v1",
                    kind: "PersistentVolumeClaim",
                    name: Self.objectName,
                    namespace: Self.namespace
                ),
                hostPath: core.v1.HostPathVolumeSource(path: etcdDataDir, type: "DirectoryOrCreate"),
                persistentVolumeReclaimPolicy: "Retain",
                storageClassName: storageClassNameStandard,
                volumeMode: "Filesystem"
            )
        )
    }

    /// Builds the descriptive PersistentVolumeClaim.
    ///
    /// Pre-binding: `spec.volumeName` is set to `etcd-data` (the PV name) so that
    /// the apiserver binds this claim to the specific PV we created above.
    func buildPVC() -> core.v1.PersistentVolumeClaim {
        core.v1.PersistentVolumeClaim(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    "kanata.io/managed-by": "etcd-descriptive-objects-applier",
                ],
                name: Self.objectName,
                namespace: Self.namespace
            ),
            spec: core.v1.PersistentVolumeClaimSpec(
                accessModes: ["ReadWriteOnce"],
                resources: core.v1.VolumeResourceRequirements(
                    requests: ["storage": Quantity(stringLiteral: Self.capacity)]
                ),
                storageClassName: storageClassNameStandard,
                volumeName: Self.objectName
            )
        )
    }

    // MARK: - Private helpers

    /// Returns true for errors that indicate the apiserver is not yet reachable.
    /// These are expected during startup and should trigger a retry.
    private func isConnectivityError(_ error: Error) -> Bool {
        // SwiftkubeClientError.statusError with codes < 400 or 5xx can indicate
        // transient issues. NIO URLError / connection refused are non-SwiftkubeClient errors.
        if let scError = error as? SwiftkubeClientError {
            if case .statusError(let status) = scError {
                // 4xx (except 404/409 already handled in callers): propagate as logic errors.
                // 5xx: treat as transient.
                let code = status.code ?? 0
                return code >= 500
            }
            // Other SwiftkubeClientError variants (e.g. .unknownResponse) are transient.
            return true
        }
        // Non-SwiftkubeClient errors are typically URLError / NIO connection errors — transient.
        return true
    }
}
