import Foundation

// MARK: - RawEndpointSlice
//
// SwiftkubeModel の discovery.v1.EndpointSlice は list レスポンスのデコードに失敗するため、
// ProxyReconciler が必要とする最小フィールドだけを持つ独自 struct を使う。
//
// K8s は「要素がない配列」を null またはフィールド省略で返すことがある。
// (例: endpoints=null, addresses=null)。
// Swift の [T] は null を受け付けないため、すべての配列フィールドを
// optional + decodeIfPresent で受け取り、nil なら空配列へ変換する。

/// EndpointSlice の必要最小フィールド。JSON から直接デコードする。
public struct RawEndpointSlice: Sendable, Codable, Equatable {
    public let metadata: RawEndpointSliceMeta
    public let addressType: String
    /// K8s は空スライスの場合 null または省略で返すことがある。nil → 空配列として扱う。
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
        let c = try decoder.container(keyedBy: CodingKeys.self)
        metadata    = try c.decode(RawEndpointSliceMeta.self, forKey: .metadata)
        addressType = try c.decode(String.self, forKey: .addressType)
        // null または欠落 → 空配列
        endpoints   = try c.decodeIfPresent([RawEndpoint].self, forKey: .endpoints) ?? []
        ports       = try c.decodeIfPresent([RawEndpointPort].self, forKey: .ports)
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
        let c = try decoder.container(keyedBy: CodingKeys.self)
        namespace       = try c.decodeIfPresent(String.self, forKey: .namespace)
        uid             = try c.decodeIfPresent(String.self, forKey: .uid)
        resourceVersion = try c.decodeIfPresent(String.self, forKey: .resourceVersion)
        // null または欠落 → nil のまま (使う側で ?? [:])
        labels          = try c.decodeIfPresent([String: String].self, forKey: .labels)
    }
}

public struct RawEndpoint: Sendable, Codable, Equatable {
    /// K8s は addresses=null を返すことがある。nil → 空配列として扱う。
    public let addresses: [String]
    public let conditions: RawEndpointConditions?

    public init(addresses: [String] = [], conditions: RawEndpointConditions? = nil) {
        self.addresses = addresses
        self.conditions = conditions
    }

    private enum CodingKeys: String, CodingKey {
        case addresses, conditions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // null または欠落 → 空配列
        addresses  = try c.decodeIfPresent([String].self, forKey: .addresses) ?? []
        conditions = try c.decodeIfPresent(RawEndpointConditions.self, forKey: .conditions)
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

// MARK: - RawEndpointSliceList (list レスポンス全体)

struct RawEndpointSliceList: Codable {
    let metadata: RawListMeta
    let items: [RawEndpointSlice]
}

struct RawListMeta: Codable {
    let resourceVersion: String?
}
