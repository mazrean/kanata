// Sources/ClusterManager/ClusterPaths.swift
//
// Pure computed properties that derive all paths, labels, and names from a cluster name.
// Other modules must never hard-code paths; always go through this type.

import Foundation

/// Value type that derives all paths, labels, and names from a cluster name.
/// Other modules must always obtain paths through this type.
public struct ClusterPaths: Sendable {
    /// Sanitized cluster name
    public let name: String
    private let home: String

    /// - Parameters:
    ///   - name: Cluster name. Throws `ClusterNameError` if it does not pass `validate(name:)`.
    ///   - home: Home directory. Defaults to `NSHomeDirectory()`.
    public init(name: String, home: String = NSHomeDirectory()) throws {
        try ClusterPaths.validate(name: name)
        self.name = name
        self.home = home
    }

    // MARK: - launchd / Mach service

    /// launchd node label (= "io.kanata.kanata.<name>")
    public var nodeLabel: String { "io.kanata.kanata.\(name)" }

    // MARK: - Directory / file paths

    /// Root directory for all clusters (= "~/.kanata/clusters")
    public var clustersRoot: String { "\(home)/.kanata/clusters" }

    /// State root directory for this cluster (= "~/.kanata/clusters/<name>")
    public var stateDir: String { "\(clustersRoot)/\(name)" }

    /// Runtime file directory (= "~/.kanata/clusters/<name>/run")
    public var runDir: String { "\(stateDir)/run" }

    /// PKI file directory (= "~/.kanata/clusters/<name>/pki")
    public var pkiDir: String { "\(stateDir)/pki" }

    /// Static pod manifest directory (= "~/.kanata/clusters/<name>/static-pods")
    public var staticPodsDir: String { "\(stateDir)/static-pods" }

    /// Storage root directory for persistent volumes and etcd data (= "~/.kanata/clusters/<name>/storage")
    public var storageDir: String { "\(stateDir)/storage" }

    /// etcd data directory mounted as a hostPath volume (= "~/.kanata/clusters/<name>/storage/etcd-data")
    public var etcdDataDir: String { "\(storageDir)/etcd-data" }

    /// Returns the backing host directory for a dynamically provisioned PersistentVolume.
    ///
    /// - Parameter pvName: The PersistentVolume name assigned by the provisioner.
    /// - Returns: Absolute path string "~/.kanata/clusters/<name>/storage/pv/<pvName>".
    public func dynamicPVDir(pvName: String) -> String { "\(storageDir)/pv/\(pvName)" }

    /// CoreDNS config directory (= "~/.kanata/clusters/<name>/run/coredns")
    public var coreDNSConfigDir: String { "\(runDir)/coredns" }

    /// Admin kubeconfig path (= "~/.kanata/clusters/<name>/admin.kubeconfig")
    public var adminKubeconfigPath: String { "\(stateDir)/admin.kubeconfig" }

    /// Cluster metadata JSON path (= "~/.kanata/clusters/<name>/cluster.json")
    public var clusterMetadataPath: String { "\(stateDir)/cluster.json" }

    /// Node launchd plist path (= "~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist")
    public var nodePlistPath: String { "\(stateDir)/io.kanata.kanata.\(name).plist" }

    // MARK: - kubeconfig names

    /// kubeconfig context name (= "kanata-<name>")
    public var contextName: String { "kanata-\(name)" }

    /// kubeconfig cluster name (= "kanata-<name>")
    public var kubeClusterName: String { "kanata-\(name)" }

    /// kubeconfig user name (= "kanata-<name>-admin")
    public var kubeUserName: String { "kanata-\(name)-admin" }

    // MARK: - Per-node derivation helpers (pure functions)

    /// Returns a worker node name following kind convention.
    ///
    /// The first worker is `<cluster>-worker`; subsequent ones are `<cluster>-worker2`, `<cluster>-worker3`, …
    ///
    /// - Parameter workerIndex: Zero-based worker index (0 → `<cluster>-worker`, 1 → `<cluster>-worker2`, …).
    /// - Returns: Worker node name string.
    public func workerNodeName(workerIndex: Int) -> String {
        if workerIndex == 0 {
            return "\(name)-worker"
        } else {
            return "\(name)-worker\(workerIndex + 1)"
        }
    }

    /// Returns the gateway IP for a node.
    ///
    /// ADR-0023 D-3 rule: control-plane (host) = `.5`, workers = `.6`, `.7`, …
    ///   - nodeIndex=0 → `.5` (control-plane/host)
    ///   - nodeIndex=1 → `.6` (1st worker)
    ///   - nodeIndex=2 → `.7` (2nd worker)
    ///
    /// - Parameters:
    ///   - subnet: Subnet string in "192.168.<N>.0" format.
    ///   - nodeIndex: Zero-based node index (0=control-plane, 1=worker1, …).
    /// - Returns: Gateway IP string in "192.168.<N>.<M>" format.
    public static func gatewayIP(subnet: String, nodeIndex: Int) -> String {
        // subnet is in "192.168.<N>.0" format; replace the trailing "0" with the host octet.
        let prefix = subnet.hasSuffix(".0") ? String(subnet.dropLast(1)) : subnet + "."
        let hostOctet = 5 + nodeIndex
        return "\(prefix)\(hostOctet)"
    }

    /// Returns the kubelet port for a node.
    ///
    /// - Parameters:
    ///   - base: The cluster's base kubelet port (`ClusterDescriptor.kubeletPort`).
    ///   - nodeIndex: Zero-based node index (0=control-plane, 1=worker1, …).
    /// - Returns: The kubelet port number for that node.
    public static func kubeletPort(base: Int, nodeIndex: Int) -> Int {
        return base + nodeIndex
    }

    // MARK: - LoadBalancer VIP derivation helpers (pure functions)

    /// Returns the full LoadBalancer Service VIP pool as an array of IP strings.
    ///
    /// The VIP pool is the set of addresses formed by replacing the last octet of `subnet`
    /// with values from `start` to `end`. The defaults (start=200, end=250) match the
    /// defaults of `ClusterDescriptor.loadBalancerVIPStart/End`.
    ///
    /// - Parameters:
    ///   - subnet: Subnet string in "192.168.<N>.0" format.
    ///   - start:  Inclusive start value for the last octet. Default 200.
    ///   - end:    Inclusive end value for the last octet. Default 250.
    /// - Returns: Array of VIP strings (in order from start to end).
    ///            Returns an empty array if `start > end` or `subnet` format is invalid.
    public static func loadBalancerVIPs(subnet: String, start: Int = 200, end: Int = 250) -> [String] {
        guard start <= end else { return [] }
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return [] }
        return (start...end).map { octet in
            parts[3] = "\(octet)"
            return parts.joined(separator: ".")
        }
    }

    /// Returns a single LoadBalancer Service VIP by index.
    ///
    /// Single-element access variant of `loadBalancerVIPs(subnet:start:end:)`.
    /// Used by the B1 (LoadBalancer) team when allocating VIPs one at a time.
    ///
    /// - Parameters:
    ///   - subnet: Subnet string in "192.168.<N>.0" format.
    ///   - index:  Zero-based index within the pool.
    ///   - start:  Inclusive start value for the last octet. Default 200.
    ///   - end:    Inclusive end value for the last octet. Default 250.
    /// - Returns: VIP string. Returns `nil` if `index` is out of range or `subnet` format is invalid.
    public static func loadBalancerVIP(subnet: String, index: Int, start: Int = 200, end: Int = 250) -> String? {
        let octet = start + index
        guard octet <= end else { return nil }
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return nil }
        parts[3] = "\(octet)"
        return parts.joined(separator: ".")
    }

    // MARK: - Validation

    /// Validates that a cluster name satisfies the naming rules.
    ///
    /// Rules:
    /// - Allowed characters: `[a-z0-9-]`
    /// - Length: 1-63 characters
    /// - Must not start or end with a hyphen
    ///
    /// Throws `ClusterNameError` if the name is invalid.
    /// This is the sole validation function; all modules use sanitized names.
    public static func validate(name: String) throws {
        guard !name.isEmpty else {
            throw ClusterNameError(description: "cluster name must not be empty")
        }
        guard name.count <= 63 else {
            throw ClusterNameError(
                description: "cluster name '\(name)' exceeds 63 characters (got \(name.count))"
            )
        }
        guard name.first != "-" && name.last != "-" else {
            throw ClusterNameError(
                description: "cluster name '\(name)' must not start or end with a hyphen"
            )
        }
        let pattern = "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            throw ClusterNameError(description: "internal error: could not compile cluster name validation regex")
        }
        let range = NSRange(name.startIndex..., in: name)
        guard regex.firstMatch(in: name, range: range) != nil else {
            throw ClusterNameError(
                description: "cluster name '\(name)' contains invalid characters — only [a-z0-9-] are allowed"
            )
        }
    }
}

/// Error thrown when a cluster name does not satisfy the naming rules.
public struct ClusterNameError: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}
