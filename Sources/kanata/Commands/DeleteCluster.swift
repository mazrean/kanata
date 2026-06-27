// Sources/kanata/Commands/DeleteCluster.swift
//
// kanata delete cluster <name> [--force]
// ADR-0021 §C-3: Subcommand for deleting a cluster.

import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import Logging

/// `kanata delete cluster <name>` — Stops the cluster and removes its state directory.
struct DeleteCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cluster",
        abstract: "Delete a kanata cluster."
    )

    @Argument(help: "Cluster name to delete.")
    var name: String

    @Flag(help: "Skip confirmation prompt.")
    var force: Bool = false

    mutating func run() async throws {
        // Root guard: bootout also uses the gui/<uid> domain and will fail when run as root.
        // Additionally, ~/.kube/config updates would target /var/root/ and have no effect for normal users.
        // Leftovers accidentally created as root (/var/root/.kanata) must be removed manually with:
        // sudo rm -rf /var/root/.kanata
        if getuid() == 0 {
            throw ValidationError(
                "delete cluster must run as your normal user, not root. "
                    + "launchd's gui/<uid> domain requires your login session. "
                    + "Run: `make delete-cluster` (without sudo)."
            )
        }

        let logger = Logger(label: "kanata.delete-cluster")

        // 1. Verify the cluster exists
        let registry = ClusterRegistry()
        guard var descriptor = try await registry.get(name: name) else {
            throw ValidationError("no such cluster: '\(name)'")
        }

        // 2. Confirmation prompt (unless --force is passed)
        if !force {
            print("Delete cluster '\(name)'? [y/N] ", terminator: "")
            let answer = readLine() ?? ""
            guard answer == "y" || answer == "Y" else {
                print("Aborted.")
                return
            }
        }

        let paths = try ClusterPaths(name: name)

        // 3. Update status to .deleting
        descriptor.status = .deleting
        try await registry.update(descriptor)

        // 4. Stop the node (ADR-0022: netd has been removed; only the single node job remains).
        // The node (run-node) receives SIGTERM and stops all pod VMs, then releases the cluster's vmnet network.
        // The old netd bootout is no longer needed (network ownership has been consolidated into run-node).
        try LaunchdManager.bootoutNode(paths: paths, userID: getuid())

        // 5. Remove the kanata-<name> entry from ~/.kube/config
        let userKubeconfig = "\(NSHomeDirectory())/.kube/config"
        try KubeconfigMerger.removeCluster(
            contextName: paths.contextName,
            clusterName: paths.kubeClusterName,
            userName: paths.kubeUserName,
            from: userKubeconfig,
            logger: logger
        )

        // 6. Remove the entire state directory
        try FileManager.default.removeItem(atPath: paths.stateDir)

        // 7. Remove from registry.
        // cluster.json may already be gone (removed with the stateDir), so notFound is expected here.
        // Ignore the error.
        try? await registry.remove(name: name)

        // 8. Success message
        print("Cluster '\(name)' deleted.")
    }
}
