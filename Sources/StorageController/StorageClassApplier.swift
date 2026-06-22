// Sources/StorageController/StorageClassApplier.swift
//
// Applies the default "standard" StorageClass to the cluster.
//
// The StorageClass object is idempotent: if a StorageClass named "standard" already
// exists the function returns without error. This matches the create-or-ignore-if-exists
// pattern used by the other bootstrap objects in this project.
//
// Intended to be called once after the apiserver becomes ready, before the
// PVCProvisioner control loop is started.
//
// Wiring (W2-G):
//   let applier = StorageClassApplier(client: kubeClient, logger: logger)
//   try await applier.apply()

import Foundation
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - K8sStorageClassClient

/// Protocol abstracting StorageClass CRUD for the "standard" class.
/// Conformed to by KubernetesClient below; the wiring agent passes KubernetesClient directly.
public protocol K8sStorageClassClient: Sendable {
    /// Gets a StorageClass by name. Throws SwiftkubeClientError.statusError(404) when absent.
    func getStorageClass(name: String) async throws -> storage.v1.StorageClass
    /// Creates a cluster-scoped StorageClass.
    func createStorageClass(_ sc: storage.v1.StorageClass) async throws -> storage.v1.StorageClass
}

// MARK: - KubernetesClient adapter

extension KubernetesClient: K8sStorageClassClient {
    public func getStorageClass(name: String) async throws -> storage.v1.StorageClass {
        try await storageV1.storageClasses.get(name: name)
    }

    public func createStorageClass(_ sc: storage.v1.StorageClass) async throws -> storage.v1.StorageClass {
        try await storageV1.storageClasses.create(sc)
    }
}

// MARK: - StorageClassApplier

/// Applies the default `standard` StorageClass.
///
/// Call `apply()` once after the apiserver is reachable. The operation is idempotent:
/// if the StorageClass already exists it is left unchanged.
///
/// Example (wiring agent):
/// ```swift
/// let applier = StorageClassApplier(client: kubeClient, logger: logger)
/// try await applier.apply()
/// ```
public struct StorageClassApplier: Sendable {

    private let client: any K8sStorageClassClient
    private let logger: Logger

    /// - Parameters:
    ///   - client: Any type that conforms to `K8sStorageClassClient`; production code
    ///             passes the existing `KubernetesClient` instance.
    ///   - logger: Logger (label recommended: `"kanata.storageclass"`).
    public init(client: any K8sStorageClassClient, logger: Logger) {
        self.client = client
        self.logger = logger
    }

    // MARK: - Public API

    /// Creates the `standard` StorageClass when it is absent, no-ops if it exists.
    ///
    /// - Throws: Any error from the API server other than a 409 Conflict (which is
    ///           treated as "already exists" and silently swallowed).
    public func apply() async throws {
        // Check existence first to keep the log noise low on restarts.
        do {
            _ = try await client.getStorageClass(name: storageClassNameStandard)
            logger.debug(
                "StorageClassApplier: 'standard' StorageClass already exists, skipping",
                metadata: ["name": "\(storageClassNameStandard)"]
            )
            return
        } catch let error as SwiftkubeClientError {
            if case .statusError(let status) = error, status.code == 404 {
                // Expected: class does not exist yet. Fall through to create.
            } else {
                throw error
            }
        }

        let sc = buildStorageClass()
        do {
            _ = try await client.createStorageClass(sc)
            logger.info(
                "StorageClassApplier: created 'standard' StorageClass",
                metadata: [
                    "provisioner": "kanata.io/host-path",
                    "reclaimPolicy": "Delete",
                    "volumeBindingMode": "Immediate",
                ]
            )
        } catch let error as SwiftkubeClientError {
            // 409 Conflict: race between two run-node processes (unlikely but possible).
            // Treat as "already exists" — safe to continue.
            if case .statusError(let status) = error, status.code == 409 {
                logger.debug("StorageClassApplier: 409 conflict on create — already exists, ignoring")
                return
            }
            throw error
        }
    }

    // MARK: - Private

    private func buildStorageClass() -> storage.v1.StorageClass {
        storage.v1.StorageClass(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    // Marks this class as the cluster-wide default so that PVCs with
                    // an empty storageClassName are automatically routed to this class.
                    "storageclass.kubernetes.io/is-default-class": "true",
                ],
                name: storageClassNameStandard
            ),
            provisioner: "kanata.io/host-path",
            reclaimPolicy: "Delete",
            volumeBindingMode: "Immediate"
        )
    }
}
