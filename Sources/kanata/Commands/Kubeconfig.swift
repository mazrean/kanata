// Sources/kanata/Commands/Kubeconfig.swift
//
// kanata kubeconfig [<name>] [--merge]
// ADR-0021 §C-5: Subcommand for kubeconfig operations.

import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import Logging

/// `kanata kubeconfig [<name>]` — Manages kubeconfig for kanata clusters.
///
/// No argument: re-merges all kanata contexts into `~/.kube/config` (idempotent).
/// With argument: prints the admin.kubeconfig for the specified cluster to stdout.
/// --merge: merges the specified cluster's admin.kubeconfig into ~/.kube/config.
struct Kubeconfig: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kubeconfig",
        abstract: "Manage kubeconfig for kanata clusters."
    )

    @Argument(help: "Cluster name (default: list all kanata contexts).")
    var name: String?

    @Flag(help: "Merge into ~/.kube/config (non-destructive).")
    var merge: Bool = false

    mutating func run() async throws {
        let logger = Logger(label: "kanata.kubeconfig")
        let userKubeconfig = "\(NSHomeDirectory())/.kube/config"

        if let clusterName = name {
            // Cluster name specified: verify it exists
            let registry = ClusterRegistry()
            guard try await registry.get(name: clusterName) != nil else {
                throw ValidationError("no such cluster: '\(clusterName)'")
            }
            let paths = try ClusterPaths(name: clusterName)

            if merge {
                // --merge: merge admin.kubeconfig into ~/.kube/config
                try KubeconfigMerger.mergeNonDestructive(
                    adminKubeconfigPath: paths.adminKubeconfigPath,
                    into: userKubeconfig,
                    logger: logger
                )
                print("Merged '\(clusterName)' into \(userKubeconfig)")
            } else {
                // No --merge: print the contents of admin.kubeconfig to stdout
                guard let content = try? String(contentsOfFile: paths.adminKubeconfigPath, encoding: .utf8) else {
                    throw ValidationError("admin.kubeconfig not found for cluster '\(clusterName)': \(paths.adminKubeconfigPath)")
                }
                print(content, terminator: "")
            }
        } else {
            // No cluster name specified: re-merge all clusters into ~/.kube/config
            let registry = ClusterRegistry()
            let clusters = try await registry.list()

            guard !clusters.isEmpty else {
                print("No clusters found. Create one with: kanata create cluster <name>")
                return
            }

            for descriptor in clusters {
                let paths = try ClusterPaths(name: descriptor.name)
                guard FileManager.default.fileExists(atPath: paths.adminKubeconfigPath) else {
                    logger.warning(
                        "admin.kubeconfig not found — skipping",
                        metadata: ["cluster": "\(descriptor.name)", "path": "\(paths.adminKubeconfigPath)"]
                    )
                    continue
                }
                try KubeconfigMerger.mergeNonDestructive(
                    adminKubeconfigPath: paths.adminKubeconfigPath,
                    into: userKubeconfig,
                    logger: logger
                )
            }
            print("Merged \(clusters.count) cluster(s) into \(userKubeconfig)")
        }
    }
}
