// ShimMessages.swift — Hand-written SwiftProtobuf messages from shim.proto
// Source of truth: Sources/KanataShimAPI/shim.proto
// Regenerate with: protoc + protoc-gen-swift (deferred to M3+)

import Foundation
import GRPCProtobuf
import SwiftProtobuf

// MARK: - VolumeMount

public struct ShimV1_VolumeMount: Sendable {
    public var name: String = ""
    public var mountPath: String = ""
    public var readOnly: Bool = false
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_VolumeMount: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.VolumeMount"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}name\0\0\u{02}mount_path\0\0\u{03}read_only\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.name) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.mountPath) }()
            case 3: try { try decoder.decodeSingularBoolField(value: &self.readOnly) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.name.isEmpty { try visitor.visitSingularStringField(value: self.name, fieldNumber: 1) }
        if !self.mountPath.isEmpty { try visitor.visitSingularStringField(value: self.mountPath, fieldNumber: 2) }
        if self.readOnly { try visitor.visitSingularBoolField(value: self.readOnly, fieldNumber: 3) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_VolumeMount, rhs: ShimV1_VolumeMount) -> Bool {
        if lhs.name != rhs.name { return false }
        if lhs.mountPath != rhs.mountPath { return false }
        if lhs.readOnly != rhs.readOnly { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - VolumeSpec

public struct ShimV1_VolumeSpec: Sendable {
    public var name: String = ""
    public var hostPath: String = ""
    public var readOnly: Bool = false
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_VolumeSpec: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.VolumeSpec"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}name\0\0\u{02}host_path\0\0\u{03}read_only\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.name) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.hostPath) }()
            case 3: try { try decoder.decodeSingularBoolField(value: &self.readOnly) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.name.isEmpty { try visitor.visitSingularStringField(value: self.name, fieldNumber: 1) }
        if !self.hostPath.isEmpty { try visitor.visitSingularStringField(value: self.hostPath, fieldNumber: 2) }
        if self.readOnly { try visitor.visitSingularBoolField(value: self.readOnly, fieldNumber: 3) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_VolumeSpec, rhs: ShimV1_VolumeSpec) -> Bool {
        if lhs.name != rhs.name { return false }
        if lhs.hostPath != rhs.hostPath { return false }
        if lhs.readOnly != rhs.readOnly { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - ContainerSpec

public struct ShimV1_ContainerSpec: Sendable {
    public var id: String = ""
    public var image: String = ""
    public var command: [String] = []
    public var args: [String] = []
    public var env: [String] = []
    public var workingDir: String = ""
    public var cpuMilli: Int64 = 0
    public var memoryBytes: Int64 = 0
    public var volumeMounts: [ShimV1_VolumeMount] = []
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ContainerSpec: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ContainerSpec"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}id\0\0\u{02}image\0\0\u{03}command\0\0\u{04}args\0\0\u{05}env\0\0\u{06}working_dir\0\0\u{07}cpu_milli\0\0\u{08}memory_bytes\0\0\u{09}volume_mounts\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.id) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.image) }()
            case 3: try { try decoder.decodeRepeatedStringField(value: &self.command) }()
            case 4: try { try decoder.decodeRepeatedStringField(value: &self.args) }()
            case 5: try { try decoder.decodeRepeatedStringField(value: &self.env) }()
            case 6: try { try decoder.decodeSingularStringField(value: &self.workingDir) }()
            case 7: try { try decoder.decodeSingularInt64Field(value: &self.cpuMilli) }()
            case 8: try { try decoder.decodeSingularInt64Field(value: &self.memoryBytes) }()
            case 9: try { try decoder.decodeRepeatedMessageField(value: &self.volumeMounts) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.id.isEmpty { try visitor.visitSingularStringField(value: self.id, fieldNumber: 1) }
        if !self.image.isEmpty { try visitor.visitSingularStringField(value: self.image, fieldNumber: 2) }
        if !self.command.isEmpty { try visitor.visitRepeatedStringField(value: self.command, fieldNumber: 3) }
        if !self.args.isEmpty { try visitor.visitRepeatedStringField(value: self.args, fieldNumber: 4) }
        if !self.env.isEmpty { try visitor.visitRepeatedStringField(value: self.env, fieldNumber: 5) }
        if !self.workingDir.isEmpty { try visitor.visitSingularStringField(value: self.workingDir, fieldNumber: 6) }
        if self.cpuMilli != 0 { try visitor.visitSingularInt64Field(value: self.cpuMilli, fieldNumber: 7) }
        if self.memoryBytes != 0 { try visitor.visitSingularInt64Field(value: self.memoryBytes, fieldNumber: 8) }
        if !self.volumeMounts.isEmpty { try visitor.visitRepeatedMessageField(value: self.volumeMounts, fieldNumber: 9) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_ContainerSpec, rhs: ShimV1_ContainerSpec) -> Bool {
        if lhs.id != rhs.id { return false }
        if lhs.image != rhs.image { return false }
        if lhs.command != rhs.command { return false }
        if lhs.args != rhs.args { return false }
        if lhs.env != rhs.env { return false }
        if lhs.workingDir != rhs.workingDir { return false }
        if lhs.cpuMilli != rhs.cpuMilli { return false }
        if lhs.memoryBytes != rhs.memoryBytes { return false }
        if lhs.volumeMounts != rhs.volumeMounts { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - DNSConfig

/// Pod の DNS 設定。CreatePodRequest に含め shim が resolv.conf 生成に使う。
public struct ShimV1_DNSConfig: Sendable {
    /// DNS ポリシー文字列: "ClusterFirst" / "ClusterFirstWithHostNet" / "Default" / "None"
    public var policy: String = "ClusterFirst"
    /// 上書きするネームサーバー IP リスト
    public var nameservers: [String] = []
    /// 上書きする search ドメインリスト
    public var searches: [String] = []
    /// resolv.conf options に追記するエントリ (e.g. "ndots:5")
    public var options: [String] = []
    /// クラスタ DNS サーバー IP (ClusterFirst 時に使う; 空なら 10.96.0.10)
    public var clusterDNS: String = ""
    /// クラスタドメイン (e.g. "cluster.local")
    public var clusterDomain: String = ""
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_DNSConfig: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.DNSConfig"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}policy\0\0\u{02}nameservers\0\0\u{03}searches\0\0\u{04}options\0\0\u{05}cluster_dns\0\0\u{06}cluster_domain\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.policy) }()
            case 2: try { try decoder.decodeRepeatedStringField(value: &self.nameservers) }()
            case 3: try { try decoder.decodeRepeatedStringField(value: &self.searches) }()
            case 4: try { try decoder.decodeRepeatedStringField(value: &self.options) }()
            case 5: try { try decoder.decodeSingularStringField(value: &self.clusterDNS) }()
            case 6: try { try decoder.decodeSingularStringField(value: &self.clusterDomain) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.policy.isEmpty { try visitor.visitSingularStringField(value: self.policy, fieldNumber: 1) }
        if !self.nameservers.isEmpty { try visitor.visitRepeatedStringField(value: self.nameservers, fieldNumber: 2) }
        if !self.searches.isEmpty { try visitor.visitRepeatedStringField(value: self.searches, fieldNumber: 3) }
        if !self.options.isEmpty { try visitor.visitRepeatedStringField(value: self.options, fieldNumber: 4) }
        if !self.clusterDNS.isEmpty { try visitor.visitSingularStringField(value: self.clusterDNS, fieldNumber: 5) }
        if !self.clusterDomain.isEmpty { try visitor.visitSingularStringField(value: self.clusterDomain, fieldNumber: 6) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_DNSConfig, rhs: ShimV1_DNSConfig) -> Bool {
        if lhs.policy != rhs.policy { return false }
        if lhs.nameservers != rhs.nameservers { return false }
        if lhs.searches != rhs.searches { return false }
        if lhs.options != rhs.options { return false }
        if lhs.clusterDNS != rhs.clusterDNS { return false }
        if lhs.clusterDomain != rhs.clusterDomain { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - CreatePodRequest

public struct ShimV1_CreatePodRequest: Sendable {
    public var podUID: String = ""
    public var podName: String = ""
    public var namespace: String = ""
    public var assignedIP: String = ""
    public var netdService: String = ""
    // field 6: rootfsPath — 未使用(後方互換のため残す)
    public var kernelPath: String = ""
    public var artifactsDir: String = ""
    // field 9: 旧 ContainerSpec container — 削除済み(後方互換 wire は unknownFields に落ちる)
    public var initContainers: [ShimV1_ContainerSpec] = []
    public var containers: [ShimV1_ContainerSpec] = []
    public var volumes: [ShimV1_VolumeSpec] = []
    /// run-dir — shim がログを書く場所の親。logs は <runDir>/pods/<uid>/logs/<container>.log
    public var runDir: String = ""
    /// DNS 設定 (resolv.conf 生成に使う)
    public var dnsConfig: ShimV1_DNSConfig = ShimV1_DNSConfig()
    /// kanata-probe バイナリを含むホスト側ディレクトリパス (例: .build/kanata-probe)。
    /// VM 内の /run/kanata/bin に ro virtiofs share でマウントされる。
    public var probeBinDir: String = ""
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_CreatePodRequest: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.CreatePodRequest"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}pod_uid\0\0\u{02}pod_name\0\0\u{03}namespace\0\0\u{04}assigned_ip\0\0\u{05}netd_service\0\0\u{07}kernel_path\0\0\u{08}artifacts_dir\0\0\u{0A}init_containers\0\0\u{0B}containers\0\0\u{0C}volumes\0\0\u{0D}run_dir\0\0\u{0E}dns_config\0\0\u{0F}probe_bin_dir\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.podUID) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.podName) }()
            case 3: try { try decoder.decodeSingularStringField(value: &self.namespace) }()
            case 4: try { try decoder.decodeSingularStringField(value: &self.assignedIP) }()
            case 5: try { try decoder.decodeSingularStringField(value: &self.netdService) }()
            // field 6 (rootfsPath) と field 9 (旧 container) は無視してスキップ
            case 7: try { try decoder.decodeSingularStringField(value: &self.kernelPath) }()
            case 8: try { try decoder.decodeSingularStringField(value: &self.artifactsDir) }()
            case 10: try { try decoder.decodeRepeatedMessageField(value: &self.initContainers) }()
            case 11: try { try decoder.decodeRepeatedMessageField(value: &self.containers) }()
            case 12: try { try decoder.decodeRepeatedMessageField(value: &self.volumes) }()
            case 13: try { try decoder.decodeSingularStringField(value: &self.runDir) }()
            case 14: try {
                var v: ShimV1_DNSConfig? = self.dnsConfig
                try decoder.decodeSingularMessageField(value: &v)
                if let v { self.dnsConfig = v }
            }()
            case 15: try { try decoder.decodeSingularStringField(value: &self.probeBinDir) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.podUID.isEmpty { try visitor.visitSingularStringField(value: self.podUID, fieldNumber: 1) }
        if !self.podName.isEmpty { try visitor.visitSingularStringField(value: self.podName, fieldNumber: 2) }
        if !self.namespace.isEmpty { try visitor.visitSingularStringField(value: self.namespace, fieldNumber: 3) }
        if !self.assignedIP.isEmpty { try visitor.visitSingularStringField(value: self.assignedIP, fieldNumber: 4) }
        if !self.netdService.isEmpty { try visitor.visitSingularStringField(value: self.netdService, fieldNumber: 5) }
        if !self.kernelPath.isEmpty { try visitor.visitSingularStringField(value: self.kernelPath, fieldNumber: 7) }
        if !self.artifactsDir.isEmpty { try visitor.visitSingularStringField(value: self.artifactsDir, fieldNumber: 8) }
        if !self.initContainers.isEmpty { try visitor.visitRepeatedMessageField(value: self.initContainers, fieldNumber: 10) }
        if !self.containers.isEmpty { try visitor.visitRepeatedMessageField(value: self.containers, fieldNumber: 11) }
        if !self.volumes.isEmpty { try visitor.visitRepeatedMessageField(value: self.volumes, fieldNumber: 12) }
        if !self.runDir.isEmpty { try visitor.visitSingularStringField(value: self.runDir, fieldNumber: 13) }
        try visitor.visitSingularMessageField(value: self.dnsConfig, fieldNumber: 14)
        if !self.probeBinDir.isEmpty { try visitor.visitSingularStringField(value: self.probeBinDir, fieldNumber: 15) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_CreatePodRequest, rhs: ShimV1_CreatePodRequest) -> Bool {
        if lhs.podUID != rhs.podUID { return false }
        if lhs.podName != rhs.podName { return false }
        if lhs.namespace != rhs.namespace { return false }
        if lhs.assignedIP != rhs.assignedIP { return false }
        if lhs.netdService != rhs.netdService { return false }
        if lhs.kernelPath != rhs.kernelPath { return false }
        if lhs.artifactsDir != rhs.artifactsDir { return false }
        if lhs.initContainers != rhs.initContainers { return false }
        if lhs.containers != rhs.containers { return false }
        if lhs.volumes != rhs.volumes { return false }
        if lhs.runDir != rhs.runDir { return false }
        if lhs.dnsConfig != rhs.dnsConfig { return false }
        if lhs.probeBinDir != rhs.probeBinDir { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - CreatePodResponse

public struct ShimV1_CreatePodResponse: Sendable {
    public var podUID: String = ""
    public var assignedIP: String = ""
    public var bootTime: Int64 = 0
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_CreatePodResponse: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.CreatePodResponse"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}pod_uid\0\0\u{02}assigned_ip\0\0\u{03}boot_time\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.podUID) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.assignedIP) }()
            case 3: try { try decoder.decodeSingularInt64Field(value: &self.bootTime) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.podUID.isEmpty { try visitor.visitSingularStringField(value: self.podUID, fieldNumber: 1) }
        if !self.assignedIP.isEmpty { try visitor.visitSingularStringField(value: self.assignedIP, fieldNumber: 2) }
        if self.bootTime != 0 { try visitor.visitSingularInt64Field(value: self.bootTime, fieldNumber: 3) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_CreatePodResponse, rhs: ShimV1_CreatePodResponse) -> Bool {
        if lhs.podUID != rhs.podUID { return false }
        if lhs.assignedIP != rhs.assignedIP { return false }
        if lhs.bootTime != rhs.bootTime { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - StatusRequest

public struct ShimV1_StatusRequest: Sendable {
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StatusRequest: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StatusRequest"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap()

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let _ = try decoder.nextFieldNumber() {}
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StatusRequest, rhs: ShimV1_StatusRequest) -> Bool {
        lhs.unknownFields == rhs.unknownFields
    }
}

// MARK: - ContainerStatus

public struct ShimV1_ContainerStatus: Sendable {
    public var id: String = ""
    public var state: String = ""
    public var exitCode: Int32 = 0
    public var reason: String = ""
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ContainerStatus: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ContainerStatus"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}id\0\0\u{02}state\0\0\u{03}exit_code\0\0\u{04}reason\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.id) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.state) }()
            case 3: try { try decoder.decodeSingularInt32Field(value: &self.exitCode) }()
            case 4: try { try decoder.decodeSingularStringField(value: &self.reason) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.id.isEmpty { try visitor.visitSingularStringField(value: self.id, fieldNumber: 1) }
        if !self.state.isEmpty { try visitor.visitSingularStringField(value: self.state, fieldNumber: 2) }
        if self.exitCode != 0 { try visitor.visitSingularInt32Field(value: self.exitCode, fieldNumber: 3) }
        if !self.reason.isEmpty { try visitor.visitSingularStringField(value: self.reason, fieldNumber: 4) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_ContainerStatus, rhs: ShimV1_ContainerStatus) -> Bool {
        if lhs.id != rhs.id { return false }
        if lhs.state != rhs.state { return false }
        if lhs.exitCode != rhs.exitCode { return false }
        if lhs.reason != rhs.reason { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - StatusResponse

public struct ShimV1_StatusResponse: Sendable {
    public var podUID: String = ""
    public var vmState: String = ""
    public var bootTime: Int64 = 0
    public var assignedIP: String = ""
    public var containers: [ShimV1_ContainerStatus] = []
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StatusResponse: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StatusResponse"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}pod_uid\0\0\u{02}vm_state\0\0\u{03}boot_time\0\0\u{04}assigned_ip\0\0\u{05}containers\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.podUID) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.vmState) }()
            case 3: try { try decoder.decodeSingularInt64Field(value: &self.bootTime) }()
            case 4: try { try decoder.decodeSingularStringField(value: &self.assignedIP) }()
            case 5: try { try decoder.decodeRepeatedMessageField(value: &self.containers) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.podUID.isEmpty { try visitor.visitSingularStringField(value: self.podUID, fieldNumber: 1) }
        if !self.vmState.isEmpty { try visitor.visitSingularStringField(value: self.vmState, fieldNumber: 2) }
        if self.bootTime != 0 { try visitor.visitSingularInt64Field(value: self.bootTime, fieldNumber: 3) }
        if !self.assignedIP.isEmpty { try visitor.visitSingularStringField(value: self.assignedIP, fieldNumber: 4) }
        if !self.containers.isEmpty { try visitor.visitRepeatedMessageField(value: self.containers, fieldNumber: 5) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StatusResponse, rhs: ShimV1_StatusResponse) -> Bool {
        if lhs.podUID != rhs.podUID { return false }
        if lhs.vmState != rhs.vmState { return false }
        if lhs.bootTime != rhs.bootTime { return false }
        if lhs.assignedIP != rhs.assignedIP { return false }
        if lhs.containers != rhs.containers { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - StopPodRequest

public struct ShimV1_StopPodRequest: Sendable {
    public var gracePeriodSeconds: UInt32 = 0
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StopPodRequest: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StopPodRequest"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}grace_period_seconds\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularUInt32Field(value: &self.gracePeriodSeconds) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if self.gracePeriodSeconds != 0 {
            try visitor.visitSingularUInt32Field(value: self.gracePeriodSeconds, fieldNumber: 1)
        }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StopPodRequest, rhs: ShimV1_StopPodRequest) -> Bool {
        if lhs.gracePeriodSeconds != rhs.gracePeriodSeconds { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - StopPodResponse

public struct ShimV1_StopPodResponse: Sendable {
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StopPodResponse: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StopPodResponse"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap()

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let _ = try decoder.nextFieldNumber() {}
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StopPodResponse, rhs: ShimV1_StopPodResponse) -> Bool {
        lhs.unknownFields == rhs.unknownFields
    }
}

// MARK: - StopVMRequest (後方互換: S4 スパイクが使用; ShimV1_StopPodRequest を使うこと)

public struct ShimV1_StopVMRequest: Sendable {
    public var timeoutSeconds: UInt32 = 0
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StopVMRequest: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StopVMRequest"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}timeout_seconds\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularUInt32Field(value: &self.timeoutSeconds) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if self.timeoutSeconds != 0 {
            try visitor.visitSingularUInt32Field(value: self.timeoutSeconds, fieldNumber: 1)
        }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StopVMRequest, rhs: ShimV1_StopVMRequest) -> Bool {
        if lhs.timeoutSeconds != rhs.timeoutSeconds { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - ExecSetup

public struct ShimV1_ExecSetup: Sendable {
    public var containerID: String = ""
    public var processID: String = ""
    public var command: [String] = []
    public var tty: Bool = false
    public var ttyRows: UInt32 = 0
    public var ttyCols: UInt32 = 0
    public var env: [String] = []
    public var workingDir: String = ""
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ExecSetup: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ExecSetup"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}container_id\0\0\u{02}process_id\0\0\u{03}command\0\0\u{04}tty\0\0\u{05}tty_rows\0\0\u{06}tty_cols\0\0\u{07}env\0\0\u{08}working_dir\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.containerID) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.processID) }()
            case 3: try { try decoder.decodeRepeatedStringField(value: &self.command) }()
            case 4: try { try decoder.decodeSingularBoolField(value: &self.tty) }()
            case 5: try { try decoder.decodeSingularUInt32Field(value: &self.ttyRows) }()
            case 6: try { try decoder.decodeSingularUInt32Field(value: &self.ttyCols) }()
            case 7: try { try decoder.decodeRepeatedStringField(value: &self.env) }()
            case 8: try { try decoder.decodeSingularStringField(value: &self.workingDir) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.containerID.isEmpty { try visitor.visitSingularStringField(value: self.containerID, fieldNumber: 1) }
        if !self.processID.isEmpty { try visitor.visitSingularStringField(value: self.processID, fieldNumber: 2) }
        if !self.command.isEmpty { try visitor.visitRepeatedStringField(value: self.command, fieldNumber: 3) }
        if self.tty { try visitor.visitSingularBoolField(value: self.tty, fieldNumber: 4) }
        if self.ttyRows != 0 { try visitor.visitSingularUInt32Field(value: self.ttyRows, fieldNumber: 5) }
        if self.ttyCols != 0 { try visitor.visitSingularUInt32Field(value: self.ttyCols, fieldNumber: 6) }
        if !self.env.isEmpty { try visitor.visitRepeatedStringField(value: self.env, fieldNumber: 7) }
        if !self.workingDir.isEmpty { try visitor.visitSingularStringField(value: self.workingDir, fieldNumber: 8) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_ExecSetup, rhs: ShimV1_ExecSetup) -> Bool {
        if lhs.containerID != rhs.containerID { return false }
        if lhs.processID != rhs.processID { return false }
        if lhs.command != rhs.command { return false }
        if lhs.tty != rhs.tty { return false }
        if lhs.ttyRows != rhs.ttyRows { return false }
        if lhs.ttyCols != rhs.ttyCols { return false }
        if lhs.env != rhs.env { return false }
        if lhs.workingDir != rhs.workingDir { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - ResizeEvent

public struct ShimV1_ResizeEvent: Sendable {
    public var rows: UInt32 = 0
    public var cols: UInt32 = 0
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ResizeEvent: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ResizeEvent"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}rows\0\0\u{02}cols\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularUInt32Field(value: &self.rows) }()
            case 2: try { try decoder.decodeSingularUInt32Field(value: &self.cols) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if self.rows != 0 { try visitor.visitSingularUInt32Field(value: self.rows, fieldNumber: 1) }
        if self.cols != 0 { try visitor.visitSingularUInt32Field(value: self.cols, fieldNumber: 2) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_ResizeEvent, rhs: ShimV1_ResizeEvent) -> Bool {
        if lhs.rows != rhs.rows { return false }
        if lhs.cols != rhs.cols { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - ExecClientMessage

public struct ShimV1_ExecClientMessage: Sendable {
    /// oneof payload
    public enum OneOf_Payload: Sendable, Equatable {
        case setup(ShimV1_ExecSetup)
        case stdinChunk(Data)
        case resize(ShimV1_ResizeEvent)
        case stdinClose(Bool)
    }
    public var payload: OneOf_Payload? = nil

    // Convenience accessors
    public var setup: ShimV1_ExecSetup {
        get { if case .setup(let v) = payload { return v }; return ShimV1_ExecSetup() }
        set { payload = .setup(newValue) }
    }
    public var stdinChunk: Data {
        get { if case .stdinChunk(let v) = payload { return v }; return Data() }
        set { payload = .stdinChunk(newValue) }
    }
    public var resize: ShimV1_ResizeEvent {
        get { if case .resize(let v) = payload { return v }; return ShimV1_ResizeEvent() }
        set { payload = .resize(newValue) }
    }
    public var stdinClose: Bool {
        get { if case .stdinClose(let v) = payload { return v }; return false }
        set { payload = .stdinClose(newValue) }
    }

    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ExecClientMessage: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ExecClientMessage"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}setup\0\0\u{02}stdin_chunk\0\0\u{03}resize\0\0\u{04}stdin_close\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1:
                var v: ShimV1_ExecSetup? = nil
                if case .setup(let existing) = payload { v = existing }
                try decoder.decodeSingularMessageField(value: &v)
                if let v { payload = .setup(v) }
            case 2:
                var v = Data()
                if case .stdinChunk(let existing) = payload { v = existing }
                try decoder.decodeSingularBytesField(value: &v)
                payload = .stdinChunk(v)
            case 3:
                var v: ShimV1_ResizeEvent? = nil
                if case .resize(let existing) = payload { v = existing }
                try decoder.decodeSingularMessageField(value: &v)
                if let v { payload = .resize(v) }
            case 4:
                var v = false
                if case .stdinClose(let existing) = payload { v = existing }
                try decoder.decodeSingularBoolField(value: &v)
                payload = .stdinClose(v)
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        switch payload {
        case .setup(let v):
            try visitor.visitSingularMessageField(value: v, fieldNumber: 1)
        case .stdinChunk(let v):
            if !v.isEmpty { try visitor.visitSingularBytesField(value: v, fieldNumber: 2) }
        case .resize(let v):
            try visitor.visitSingularMessageField(value: v, fieldNumber: 3)
        case .stdinClose(let v):
            if v { try visitor.visitSingularBoolField(value: v, fieldNumber: 4) }
        case .none:
            break
        }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_ExecClientMessage, rhs: ShimV1_ExecClientMessage) -> Bool {
        if lhs.payload != rhs.payload { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - ExecServerMessage

public struct ShimV1_ExecServerMessage: Sendable {
    /// oneof payload
    public enum OneOf_Payload: Sendable, Equatable {
        case stdoutChunk(Data)
        case stderrChunk(Data)
        case exitCode(Int32)
    }
    public var payload: OneOf_Payload? = nil

    public var stdoutChunk: Data {
        get { if case .stdoutChunk(let v) = payload { return v }; return Data() }
        set { payload = .stdoutChunk(newValue) }
    }
    public var stderrChunk: Data {
        get { if case .stderrChunk(let v) = payload { return v }; return Data() }
        set { payload = .stderrChunk(newValue) }
    }
    public var exitCode: Int32 {
        get { if case .exitCode(let v) = payload { return v }; return 0 }
        set { payload = .exitCode(newValue) }
    }

    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ExecServerMessage: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ExecServerMessage"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}stdout_chunk\0\0\u{02}stderr_chunk\0\0\u{03}exit_code\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1:
                var v = Data()
                if case .stdoutChunk(let existing) = payload { v = existing }
                try decoder.decodeSingularBytesField(value: &v)
                payload = .stdoutChunk(v)
            case 2:
                var v = Data()
                if case .stderrChunk(let existing) = payload { v = existing }
                try decoder.decodeSingularBytesField(value: &v)
                payload = .stderrChunk(v)
            case 3:
                var v: Int32 = 0
                if case .exitCode(let existing) = payload { v = existing }
                try decoder.decodeSingularInt32Field(value: &v)
                payload = .exitCode(v)
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        switch payload {
        case .stdoutChunk(let v):
            if !v.isEmpty { try visitor.visitSingularBytesField(value: v, fieldNumber: 1) }
        case .stderrChunk(let v):
            if !v.isEmpty { try visitor.visitSingularBytesField(value: v, fieldNumber: 2) }
        case .exitCode(let v):
            try visitor.visitSingularInt32Field(value: v, fieldNumber: 3)
        case .none:
            break
        }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_ExecServerMessage, rhs: ShimV1_ExecServerMessage) -> Bool {
        if lhs.payload != rhs.payload { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - StopVMResponse

public struct ShimV1_StopVMResponse: Sendable {
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StopVMResponse: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StopVMResponse"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap()

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let _ = try decoder.nextFieldNumber() {}
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StopVMResponse, rhs: ShimV1_StopVMResponse) -> Bool {
        lhs.unknownFields == rhs.unknownFields
    }
}

// MARK: - StatisticsRequest

public struct ShimV1_StatisticsRequest: Sendable {
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StatisticsRequest: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StatisticsRequest"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap()

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let _ = try decoder.nextFieldNumber() {}
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StatisticsRequest, rhs: ShimV1_StatisticsRequest) -> Bool {
        lhs.unknownFields == rhs.unknownFields
    }
}

// MARK: - ContainerStats

/// 単一コンテナの CPU/メモリ統計。StatisticsResponse.containers の要素。
public struct ShimV1_ContainerStats: Sendable {
    /// コンテナ ID (KanataPodShim 内の containerStatuses キーと一致)。
    public var id: String = ""
    /// CPU 累積使用量 (マイクロ秒)。cAdvisor 規約: usageUsec / 1e6 で秒換算する。
    public var cpuUsageUsec: UInt64 = 0
    /// メモリ使用量 (バイト、cgroup memory.current 相当)。
    public var memoryUsageBytes: UInt64 = 0
    /// メモリ Working Set (バイト)。cAdvisor 規約: usageBytes - inactiveFile (0 クランプ)。
    public var memoryWorkingSetBytes: UInt64 = 0
    /// メモリ上限 (バイト、cgroup memory.max)。
    public var memoryLimitBytes: UInt64 = 0
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ContainerStats: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ContainerStats"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}id\0\0\u{02}cpu_usage_usec\0\0\u{03}memory_usage_bytes\0\0\u{04}memory_working_set_bytes\0\0\u{05}memory_limit_bytes\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.id) }()
            case 2: try { try decoder.decodeSingularUInt64Field(value: &self.cpuUsageUsec) }()
            case 3: try { try decoder.decodeSingularUInt64Field(value: &self.memoryUsageBytes) }()
            case 4: try { try decoder.decodeSingularUInt64Field(value: &self.memoryWorkingSetBytes) }()
            case 5: try { try decoder.decodeSingularUInt64Field(value: &self.memoryLimitBytes) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.id.isEmpty { try visitor.visitSingularStringField(value: self.id, fieldNumber: 1) }
        if self.cpuUsageUsec != 0 { try visitor.visitSingularUInt64Field(value: self.cpuUsageUsec, fieldNumber: 2) }
        if self.memoryUsageBytes != 0 { try visitor.visitSingularUInt64Field(value: self.memoryUsageBytes, fieldNumber: 3) }
        if self.memoryWorkingSetBytes != 0 { try visitor.visitSingularUInt64Field(value: self.memoryWorkingSetBytes, fieldNumber: 4) }
        if self.memoryLimitBytes != 0 { try visitor.visitSingularUInt64Field(value: self.memoryLimitBytes, fieldNumber: 5) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_ContainerStats, rhs: ShimV1_ContainerStats) -> Bool {
        if lhs.id != rhs.id { return false }
        if lhs.cpuUsageUsec != rhs.cpuUsageUsec { return false }
        if lhs.memoryUsageBytes != rhs.memoryUsageBytes { return false }
        if lhs.memoryWorkingSetBytes != rhs.memoryWorkingSetBytes { return false }
        if lhs.memoryLimitBytes != rhs.memoryLimitBytes { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - StatisticsResponse

/// Statistics RPC のレスポンス。全コンテナの統計と VM ブート時刻を含む。
public struct ShimV1_StatisticsResponse: Sendable {
    public var containers: [ShimV1_ContainerStats] = []
    /// VM ブート時刻 (Unix タイムスタンプ秒)。container_start_time_seconds ラベルに使う。
    public var bootTime: Int64 = 0
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StatisticsResponse: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StatisticsResponse"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}containers\0\0\u{02}boot_time\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeRepeatedMessageField(value: &self.containers) }()
            case 2: try { try decoder.decodeSingularInt64Field(value: &self.bootTime) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.containers.isEmpty { try visitor.visitRepeatedMessageField(value: self.containers, fieldNumber: 1) }
        if self.bootTime != 0 { try visitor.visitSingularInt64Field(value: self.bootTime, fieldNumber: 2) }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StatisticsResponse, rhs: ShimV1_StatisticsResponse) -> Bool {
        if lhs.containers != rhs.containers { return false }
        if lhs.bootTime != rhs.bootTime { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}
