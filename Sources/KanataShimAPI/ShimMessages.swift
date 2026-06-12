// ShimMessages.swift — Hand-written SwiftProtobuf messages from shim.proto
// Source of truth: Sources/KanataShimAPI/shim.proto
// Regenerate with: protoc + protoc-gen-swift (see shim.proto header)

import GRPCProtobuf
import SwiftProtobuf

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

// MARK: - StatusResponse

public struct ShimV1_StatusResponse: Sendable {
    public var podUID: String = ""
    public var vmState: String = ""
    public var bootTime: Int64 = 0
    public var unknownFields = SwiftProtobuf.UnknownStorage()
    public init() {}
}

extension ShimV1_StatusResponse: SwiftProtobuf.Message, SwiftProtobuf._MessageImplementationBase,
    SwiftProtobuf._ProtoNameProviding
{
    public static let protoMessageName: String = "kanata.shim.v1.StatusResponse"
    public static let _protobuf_nameMap = SwiftProtobuf._NameMap(
        bytecode: "\0\u{01}pod_uid\0\0\u{02}vm_state\0\0\u{03}boot_time\0"
    )

    public mutating func decodeMessage<D: SwiftProtobuf.Decoder>(decoder: inout D) throws {
        while let fieldNumber = try decoder.nextFieldNumber() {
            switch fieldNumber {
            case 1: try { try decoder.decodeSingularStringField(value: &self.podUID) }()
            case 2: try { try decoder.decodeSingularStringField(value: &self.vmState) }()
            case 3: try { try decoder.decodeSingularInt64Field(value: &self.bootTime) }()
            default: break
            }
        }
    }

    public func traverse<V: SwiftProtobuf.Visitor>(visitor: inout V) throws {
        if !self.podUID.isEmpty {
            try visitor.visitSingularStringField(value: self.podUID, fieldNumber: 1)
        }
        if !self.vmState.isEmpty {
            try visitor.visitSingularStringField(value: self.vmState, fieldNumber: 2)
        }
        if self.bootTime != 0 {
            try visitor.visitSingularInt64Field(value: self.bootTime, fieldNumber: 3)
        }
        try unknownFields.traverse(visitor: &visitor)
    }

    public static func == (lhs: ShimV1_StatusResponse, rhs: ShimV1_StatusResponse) -> Bool {
        if lhs.podUID != rhs.podUID { return false }
        if lhs.vmState != rhs.vmState { return false }
        if lhs.bootTime != rhs.bootTime { return false }
        if lhs.unknownFields != rhs.unknownFields { return false }
        return true
    }
}

// MARK: - StopVMRequest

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
