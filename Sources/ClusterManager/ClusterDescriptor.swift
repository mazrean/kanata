// Sources/ClusterManager/ClusterDescriptor.swift
//
// Cluster metadata persisted to disk.
// Saved as cluster.json at ~/.kanata/clusters/<name>/cluster.json.

import Foundation

// MARK: - NodeRole

/// Role of a virtual node. ADR-0023 D-7.
public enum NodeRole: String, Codable, Sendable {
    case controlPlane
    case worker
}

// MARK: - NodeDescriptor

/// Metadata for a single node. Stored in `ClusterDescriptor.nodes`. ADR-0023 D-7.
public struct NodeDescriptor: Codable, Sendable, Equatable {
    /// Node name (e.g., hostname, "<cluster>-worker", "<cluster>-worker2")
    public var name: String

    /// Node role
    public var role: NodeRole

    /// kubelet HTTPS port (base, base+1, ...)
    public var kubeletPort: Int

    /// Gateway VM IP address (full IP, e.g., "192.168.100.5", "192.168.100.6")
    public var gatewayIP: String

    /// kind-compatible extraPortMappings. Host port <-> container port mappings.
    ///
    /// Backward compatibility: when decoding an existing cluster.json that lacks this field,
    /// an empty array is used.
    public var extraPortMappings: [ExtraPortMapping]

    public init(
        name: String,
        role: NodeRole,
        kubeletPort: Int,
        gatewayIP: String,
        extraPortMappings: [ExtraPortMapping] = []
    ) {
        self.name = name
        self.role = role
        self.kubeletPort = kubeletPort
        self.gatewayIP = gatewayIP
        self.extraPortMappings = extraPortMappings
    }

    // MARK: - Codable (backward compatibility)

    private enum CodingKeys: String, CodingKey {
        case name, role, kubeletPort, gatewayIP, extraPortMappings
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name              = try c.decode(String.self,   forKey: .name)
        role              = try c.decode(NodeRole.self,  forKey: .role)
        kubeletPort       = try c.decode(Int.self,       forKey: .kubeletPort)
        gatewayIP         = try c.decode(String.self,   forKey: .gatewayIP)
        // Backward compatibility: old cluster.json does not have extraPortMappings, so use decodeIfPresent
        extraPortMappings = try c.decodeIfPresent([ExtraPortMapping].self, forKey: .extraPortMappings) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name,              forKey: .name)
        try c.encode(role,              forKey: .role)
        try c.encode(kubeletPort,       forKey: .kubeletPort)
        try c.encode(gatewayIP,         forKey: .gatewayIP)
        try c.encode(extraPortMappings, forKey: .extraPortMappings)
    }
}

/// Cluster metadata. Persisted as JSON at `ClusterPaths.clusterMetadataPath`.
public struct ClusterDescriptor: Sendable {
    /// Sanitized cluster name ([a-z0-9-], up to 63 characters)
    public var name: String

    /// vmnet subnet base (e.g., "192.168.100.0")
    public var subnet: String

    /// kubelet HTTPS port (in the range 10250-10349)
    public var kubeletPort: Int

    /// kubeconfig context name (= "kanata-<name>")
    public var contextName: String

    /// launchd node label (= "io.kanata.kanata.<name>")
    public var nodeLabel: String

    /// State root directory (= "~/.kanata/clusters/<name>/")
    public var stateDir: String

    /// Cluster creation timestamp (ISO 8601)
    public var createdAt: Date

    /// Cluster status
    public var status: ClusterStatus

    // MARK: - CP fields (fixed values in v1; retained for future extension)

    /// Kubernetes service CIDR (v1 default: "10.96.0.0/12")
    public var serviceCIDR: String

    /// Cluster domain (v1 default: "cluster.local")
    public var clusterDomain: String

    /// CoreDNS / kube-dns ClusterIP (v1 default: "10.96.0.10")
    public var clusterDNS: String

    // MARK: - LoadBalancer VIP pool

    /// Last octet of the first VIP address assigned to LoadBalancer Services.
    ///
    /// The VIP pool spans `.loadBalancerVIPStart` to `.loadBalancerVIPEnd` of podSubnet.
    /// Default is `.200` to `.250` (51 addresses).
    ///
    /// Backward compatibility: when decoding an existing cluster.json that lacks this field,
    /// the default value of 200 is used.
    public var loadBalancerVIPStart: Int

    /// Last octet of the final VIP address assigned to LoadBalancer Services.
    ///
    /// Backward compatibility: when decoding an existing cluster.json that lacks this field,
    /// the default value of 250 is used.
    public var loadBalancerVIPEnd: Int

    // MARK: - Multi-node (ADR-0023 D-7)

    /// Array of nodes comprising the cluster. ADR-0023 D-7.
    ///
    /// Backward compatibility: when decoding an existing cluster.json that lacks the `nodes` field,
    /// a single host control-plane entry (name=name, role=.controlPlane, kubeletPort=kubeletPort) is
    /// automatically filled in. The gatewayIP defaults to ".<subnet>.5".
    public var nodes: [NodeDescriptor]

    public init(
        name: String,
        subnet: String,
        kubeletPort: Int,
        contextName: String,
        nodeLabel: String,
        stateDir: String,
        createdAt: Date,
        status: ClusterStatus,
        serviceCIDR: String = "10.96.0.0/12",
        clusterDomain: String = "cluster.local",
        clusterDNS: String = "10.96.0.10",
        loadBalancerVIPStart: Int = 200,
        loadBalancerVIPEnd: Int = 250,
        nodes: [NodeDescriptor]? = nil
    ) {
        self.name = name
        self.subnet = subnet
        self.kubeletPort = kubeletPort
        self.contextName = contextName
        self.nodeLabel = nodeLabel
        self.stateDir = stateDir
        self.createdAt = createdAt
        self.status = status
        self.serviceCIDR = serviceCIDR
        self.clusterDomain = clusterDomain
        self.clusterDNS = clusterDNS
        self.loadBalancerVIPStart = loadBalancerVIPStart
        self.loadBalancerVIPEnd = loadBalancerVIPEnd
        // Default to a single host control-plane node when nodes is not specified
        self.nodes = nodes ?? [Self.defaultHostNode(name: name, subnet: subnet, kubeletPort: kubeletPort)]
    }

    // MARK: - Default node generation helpers

    /// Generates the host control-plane node descriptor for backward compatibility.
    ///
    /// gatewayIP is ".5" per ADR-0023 D-3 (fixed IP of the host gateway).
    public static func defaultHostNode(name: String, subnet: String, kubeletPort: Int) -> NodeDescriptor {
        // Replace the trailing ".0" of the subnet with ".5" (e.g., "192.168.100.0" -> "192.168.100.5")
        let gatewayIP = Self.gatewayIP(subnet: subnet, offset: 5)
        return NodeDescriptor(
            name: name,
            role: .controlPlane,
            kubeletPort: kubeletPort,
            gatewayIP: gatewayIP
        )
    }

    /// Returns an IP address with the last octet of the subnet base replaced by the given offset.
    ///
    /// - Parameters:
    ///   - subnet: Subnet base in "192.168.100.0" format.
    ///   - offset: Value to set for the last octet.
    /// - Returns: The resulting IP string. Returns the original subnet if the format is invalid.
    static func gatewayIP(subnet: String, offset: Int) -> String {
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return subnet }
        parts[3] = "\(offset)"
        return parts.joined(separator: ".")
    }

    // MARK: - APIServer proxy port (per-cluster, host-side)

    /// The 127.0.0.1 port that the host-side APIServerProxy binds to.
    /// The `server:` field in the admin kubeconfig also points to this value.
    ///
    /// When multiple clusters run simultaneously they all compete for port 6443; the second
    /// and later clusters fail with EADDRINUSE, leaving no proxy and causing readiness to
    /// time out against kubeconfig (127.0.0.1:proxyPort). To prevent this, the port is
    /// derived deterministically from the per-cluster kubeletPort (base) to avoid conflicts.
    public var apiserverProxyPort: Int {
        Self.apiserverProxyPort(kubeletPortBase: kubeletPort)
    }

    /// Derives the APIServerProxy port from kubeletPort base (static variant).
    /// Separated so it can be used before a ClusterDescriptor is assembled (e.g., at creation time).
    ///
    /// kubeletPort base is assigned uniquely in the range 10250-10349 by SubnetAllocator, so
    /// `6443 + (base - 10250)` yields unique ports in the range 6443-6542.
    /// The first cluster (base=10250) maps to 6443, maintaining backward compatibility with
    /// existing kubeconfigs.
    public static func apiserverProxyPort(kubeletPortBase: Int) -> Int {
        6443 + (kubeletPortBase - 10250)
    }
}

// MARK: - ClusterDescriptor: Codable

extension ClusterDescriptor: Codable {
    // Explicit CodingKeys to control auto-synthesized Codable.
    // `nodes` / `loadBalancerVIPStart` / `loadBalancerVIPEnd` are read with decodeIfPresent
    // and filled with default values when absent (backward compatibility).
    private enum CodingKeys: String, CodingKey {
        case name, subnet, kubeletPort, contextName, nodeLabel
        case stateDir, createdAt, status
        case serviceCIDR, clusterDomain, clusterDNS
        case loadBalancerVIPStart, loadBalancerVIPEnd
        case nodes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        name        = try container.decode(String.self,        forKey: .name)
        subnet      = try container.decode(String.self,        forKey: .subnet)
        kubeletPort = try container.decode(Int.self,           forKey: .kubeletPort)
        contextName = try container.decode(String.self,        forKey: .contextName)
        nodeLabel   = try container.decode(String.self,        forKey: .nodeLabel)
        stateDir    = try container.decode(String.self,        forKey: .stateDir)
        createdAt   = try container.decode(Date.self,          forKey: .createdAt)
        status      = try container.decode(ClusterStatus.self, forKey: .status)
        serviceCIDR   = try container.decodeIfPresent(String.self, forKey: .serviceCIDR)   ?? "10.96.0.0/12"
        clusterDomain = try container.decodeIfPresent(String.self, forKey: .clusterDomain) ?? "cluster.local"
        clusterDNS    = try container.decodeIfPresent(String.self, forKey: .clusterDNS)    ?? "10.96.0.10"

        // Backward compatibility: fill defaults when LoadBalancer VIP range is absent
        loadBalancerVIPStart = try container.decodeIfPresent(Int.self, forKey: .loadBalancerVIPStart) ?? 200
        loadBalancerVIPEnd   = try container.decodeIfPresent(Int.self, forKey: .loadBalancerVIPEnd)   ?? 250

        // Backward compatibility: fill a single host control-plane when nodes is absent
        if let decoded = try container.decodeIfPresent([NodeDescriptor].self, forKey: .nodes) {
            nodes = decoded
        } else {
            nodes = [Self.defaultHostNode(name: name, subnet: subnet, kubeletPort: kubeletPort)]
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(name,                 forKey: .name)
        try container.encode(subnet,               forKey: .subnet)
        try container.encode(kubeletPort,          forKey: .kubeletPort)
        try container.encode(contextName,          forKey: .contextName)
        try container.encode(nodeLabel,            forKey: .nodeLabel)
        try container.encode(stateDir,             forKey: .stateDir)
        try container.encode(createdAt,            forKey: .createdAt)
        try container.encode(status,               forKey: .status)
        try container.encode(serviceCIDR,          forKey: .serviceCIDR)
        try container.encode(clusterDomain,        forKey: .clusterDomain)
        try container.encode(clusterDNS,           forKey: .clusterDNS)
        try container.encode(loadBalancerVIPStart, forKey: .loadBalancerVIPStart)
        try container.encode(loadBalancerVIPEnd,   forKey: .loadBalancerVIPEnd)
        try container.encode(nodes,                forKey: .nodes)
    }
}

public enum ClusterStatus: String, Codable, Sendable {
    case creating   // create cluster in progress
    case running    // registered with launchd; process is running
    case stopped    // launchd bootout completed
    case deleting   // delete cluster in progress
}
