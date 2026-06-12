// ShimMessages.swift — Hand-written SwiftProtobuf messages from shim.proto
// Source of truth: Sources/KanataShimAPI/shim.proto
// Regenerate with: protoc + protoc-gen-swift (deferred to M3+)

import GRPCProtobuf
import SwiftProtobuf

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
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_ContainerSpec: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.ContainerSpec"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}id\0\0\u{02}image\0\0\u{03}command\0\0\u{04}args\0\0\u{05}env\0\0\u{06}working_dir\0\0\u{07}cpu_milli\0\0\u{08}memory_bytes\0"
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
    public var rootfsPath: String = ""
    public var kernelPath: String = ""
    public var artifactsDir: String = ""
    public var container: ShimV1_ContainerSpec? = nil
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_CreatePodRequest: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.CreatePodRequest"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}pod_uid\0\0\u{02}pod_name\0\0\u{03}namespace\0\0\u{04}assigned_ip\0\0\u{05}netd_service\0\0\u{06}rootfs_path\0\0\u{07}kernel_path\0\0\u{08}artifacts_dir\0\0\u{09}container\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.podUID) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.podName) }()
            case 3: try { try decoder.decodeSingularStringField(value: &self.namespace) }()
            case 4: try { try decoder.decodeSingularStringField(value: &self.assignedIP) }()
            case 5: try { try decoder.decodeSingularStringField(value: &self.netdService) }()
            case 6: try { try decoder.decodeSingularStringField(value: &self.rootfsPath) }()
            case 7: try { try decoder.decodeSingularStringField(value: &self.kernelPath) }()
            case 8: try { try decoder.decodeSingularStringField(value: &self.artifactsDir) }()
            case 9: try { try decoder.decodeSingularMessageField(value: &self.container) }()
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
        if !self.rootfsPath.isEmpty { try visitor.visitSingularStringField(value: self.rootfsPath, fieldNumber: 6) }
        if !self.kernelPath.isEmpty { try visitor.visitSingularStringField(value: self.kernelPath, fieldNumber: 7) }
        if !self.artifactsDir.isEmpty { try visitor.visitSingularStringField(value: self.artifactsDir, fieldNumber: 8) }
        if let containerVal = self.container {
            try visitor.visitSingularMessageField(value: containerVal, fieldNumber: 9)
        }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_CreatePodRequest, rhs: ShimV1_CreatePodRequest) -> Bool {
        if lhs.podUID != rhs.podUID { return false }
        if lhs.podName != rhs.podName { return false }
        if lhs.namespace != rhs.namespace { return false }
        if lhs.assignedIP != rhs.assignedIP { return false }
        if lhs.netdService != rhs.netdService { return false }
        if lhs.rootfsPath != rhs.rootfsPath { return false }
        if lhs.kernelPath != rhs.kernelPath { return false }
        if lhs.artifactsDir != rhs.artifactsDir { return false }
        if lhs.container != rhs.container { return false }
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
