import Foundation

// MARK: - RawEndpointSlice
//
// SwiftkubeModel's discovery.v1.EndpointSlice fails to decode list responses, so a custom
// struct containing only the minimum fields required by ProxyReconciler is used instead.
//
// K8s may return an empty array as null or by omitting the field entirely
// (e.g. endpoints=null, addresses=null).
// Since Swift's [T] does not accept null, all array fields are received as
// optional + decodeIfPresent and converted from nil to an empty array.

/// Minimum required fields for an EndpointSlice. Decoded directly from JSON.
public struct RawEndpointSlice: Sendable, Codable, Equatable {
    public let metadata: RawEndpointSliceMeta
    public let addressType: String
    /// K8s may return null or omit this field for an empty slice. nil is treated as an empty array.
    public let endpoints: [RawEndpoint]
    public let ports: [RawEndpointPort]?

    public init(
        metadata: RawEndpointSliceMeta,
        addressType: String,
        endpoints: [RawEndpoint] = [],
        ports: [RawEndpointPort]? = nil
    ) {
        self.metadata = metadata
        self.addressType = addressType
        self.endpoints = endpoints
        self.ports = ports
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case metadata, addressType, endpoints, ports
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        metadata = try container.decode(RawEndpointSliceMeta.self, forKey: .metadata)
        addressType = try container.decode(String.self, forKey: .addressType)
        // null or absent → empty array
        endpoints = try container.decodeIfPresent([RawEndpoint].self, forKey: .endpoints) ?? []
        ports = try container.decodeIfPresent([RawEndpointPort].self, forKey: .ports)
    }
}

public struct RawEndpointSliceMeta: Sendable, Codable, Equatable {
    public let namespace: String?
    public let uid: String?
    public let resourceVersion: String?
    public let labels: [String: String]?

    public init(
        namespace: String? = nil,
        uid: String? = nil,
        resourceVersion: String? = nil,
        labels: [String: String]? = nil
    ) {
        self.namespace = namespace
        self.uid = uid
        self.resourceVersion = resourceVersion
        self.labels = labels
    }

    private enum CodingKeys: String, CodingKey {
        case namespace, uid, resourceVersion, labels
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        namespace = try container.decodeIfPresent(String.self, forKey: .namespace)
        uid = try container.decodeIfPresent(String.self, forKey: .uid)
        resourceVersion = try container.decodeIfPresent(String.self, forKey: .resourceVersion)
        // null or absent → remains nil (caller uses ?? [:])
        labels = try container.decodeIfPresent([String: String].self, forKey: .labels)
    }
}

public struct RawEndpoint: Sendable, Codable, Equatable {
    /// K8s may return addresses=null. nil is treated as an empty array.
    public let addresses: [String]
    public let conditions: RawEndpointConditions?
    /// For StatefulSet pods: the pod hostname (e.g. "web-0"). Used to emit per-pod DNS records.
    public let hostname: String?

    public init(addresses: [String] = [], conditions: RawEndpointConditions? = nil, hostname: String? = nil) {
        self.addresses = addresses
        self.conditions = conditions
        self.hostname = hostname
    }

    private enum CodingKeys: String, CodingKey {
        case addresses, conditions, hostname
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // null or absent → empty array
        addresses = try container.decodeIfPresent([String].self, forKey: .addresses) ?? []
        conditions = try container.decodeIfPresent(RawEndpointConditions.self, forKey: .conditions)
        hostname = try container.decodeIfPresent(String.self, forKey: .hostname)
    }
}

public struct RawEndpointConditions: Sendable, Codable, Equatable {
    public let ready: Bool?

    public init(ready: Bool? = nil) {
        self.ready = ready
    }
}

public struct RawEndpointPort: Sendable, Codable, Equatable {
    public let name: String?
    public let port: Int32?
    public let `protocol`: String?

    public init(name: String? = nil, port: Int32? = nil, protocol: String? = nil) {
        self.name = name
        self.port = port
        self.protocol = `protocol`
    }
}

// MARK: - RawEndpointSliceList (full list response)

struct RawEndpointSliceList: Codable {
    let metadata: RawListMeta
    let items: [RawEndpointSlice]
}

struct RawListMeta: Codable {
    let resourceVersion: String?
}
