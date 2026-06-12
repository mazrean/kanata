// ShimService.swift — Hand-written gRPC stubs for PodShim service (shim.proto)
// Source of truth: Sources/KanataShimAPI/shim.proto

import GRPCCore
import GRPCProtobuf

// MARK: - PodShim namespace


public enum PodShim: Sendable {
    public static let descriptor = GRPCCore.ServiceDescriptor(
        fullyQualifiedService: "kanata.shim.v1.PodShim"
    )

    public enum Method: Sendable {
        public enum Status: Sendable {
            public typealias Input = ShimV1_StatusRequest
            public typealias Output = ShimV1_StatusResponse
            public static let descriptor = GRPCCore.MethodDescriptor(
                service: PodShim.descriptor,
                method: "Status",
                type: .unary
            )
        }
        public enum StopVM: Sendable {
            public typealias Input = ShimV1_StopVMRequest
            public typealias Output = ShimV1_StopVMResponse
            public static let descriptor = GRPCCore.MethodDescriptor(
                service: PodShim.descriptor,
                method: "StopVM",
                type: .unary
            )
        }
        public static let descriptors: [GRPCCore.MethodDescriptor] = [
            Status.descriptor,
            StopVM.descriptor,
        ]
    }
}

// MARK: - Server protocols


extension PodShim {
    public protocol StreamingServiceProtocol: GRPCCore.RegistrableRPCService {
        func status(
            request: GRPCCore.StreamingServerRequest<ShimV1_StatusRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StatusResponse>

        func stopVM(
            request: GRPCCore.StreamingServerRequest<ShimV1_StopVMRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StopVMResponse>
    }

    public protocol ServiceProtocol: PodShim.StreamingServiceProtocol {
        func status(
            request: GRPCCore.ServerRequest<ShimV1_StatusRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.ServerResponse<ShimV1_StatusResponse>

        func stopVM(
            request: GRPCCore.ServerRequest<ShimV1_StopVMRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.ServerResponse<ShimV1_StopVMResponse>
    }

    public protocol SimpleServiceProtocol: PodShim.ServiceProtocol {
        func status(
            request: ShimV1_StatusRequest,
            context: GRPCCore.ServerContext
        ) async throws -> ShimV1_StatusResponse

        func stopVM(
            request: ShimV1_StopVMRequest,
            context: GRPCCore.ServerContext
        ) async throws -> ShimV1_StopVMResponse
    }
}

// MARK: - Default implementations (streaming → unary → simple)


extension PodShim.StreamingServiceProtocol {
    public func registerMethods<Transport>(with router: inout GRPCCore.RPCRouter<Transport>)
    where Transport: GRPCCore.ServerTransport {
        router.registerHandler(
            forMethod: PodShim.Method.Status.descriptor,
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StatusRequest>(),
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StatusResponse>(),
            handler: { req, ctx in try await self.status(request: req, context: ctx) }
        )
        router.registerHandler(
            forMethod: PodShim.Method.StopVM.descriptor,
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StopVMRequest>(),
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StopVMResponse>(),
            handler: { req, ctx in try await self.stopVM(request: req, context: ctx) }
        )
    }
}


extension PodShim.ServiceProtocol {
    public func status(
        request: GRPCCore.StreamingServerRequest<ShimV1_StatusRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StatusResponse> {
        GRPCCore.StreamingServerResponse(
            single: try await self.status(
                request: GRPCCore.ServerRequest(stream: request),
                context: context
            )
        )
    }

    public func stopVM(
        request: GRPCCore.StreamingServerRequest<ShimV1_StopVMRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StopVMResponse> {
        GRPCCore.StreamingServerResponse(
            single: try await self.stopVM(
                request: GRPCCore.ServerRequest(stream: request),
                context: context
            )
        )
    }
}


extension PodShim.SimpleServiceProtocol {
    public func status(
        request: GRPCCore.ServerRequest<ShimV1_StatusRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<ShimV1_StatusResponse> {
        GRPCCore.ServerResponse(
            message: try await self.status(request: request.message, context: context),
            metadata: [:]
        )
    }

    public func stopVM(
        request: GRPCCore.ServerRequest<ShimV1_StopVMRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<ShimV1_StopVMResponse> {
        GRPCCore.ServerResponse(
            message: try await self.stopVM(request: request.message, context: context),
            metadata: [:]
        )
    }
}

// MARK: - Client


extension PodShim {
    public protocol ClientProtocol: Sendable {
        func status<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StatusRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StatusRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StatusResponse>,
            options: GRPCCore.CallOptions,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatusResponse>) async throws -> Result
        ) async throws -> Result where Result: Sendable

        func stopVM<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StopVMRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StopVMRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StopVMResponse>,
            options: GRPCCore.CallOptions,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StopVMResponse>) async throws -> Result
        ) async throws -> Result where Result: Sendable
    }

    public struct Client<Transport>: ClientProtocol where Transport: GRPCCore.ClientTransport {
        private let client: GRPCCore.GRPCClient<Transport>

        public init(wrapping client: GRPCCore.GRPCClient<Transport>) {
            self.client = client
        }

        public func status<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StatusRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StatusRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StatusResponse>,
            options: GRPCCore.CallOptions = .defaults,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatusResponse>) async throws -> Result = { try $0.message }
        ) async throws -> Result where Result: Sendable {
            try await self.client.unary(
                request: request,
                descriptor: PodShim.Method.Status.descriptor,
                serializer: serializer,
                deserializer: deserializer,
                options: options,
                onResponse: handleResponse
            )
        }

        public func stopVM<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StopVMRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StopVMRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StopVMResponse>,
            options: GRPCCore.CallOptions = .defaults,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StopVMResponse>) async throws -> Result = { try $0.message }
        ) async throws -> Result where Result: Sendable {
            try await self.client.unary(
                request: request,
                descriptor: PodShim.Method.StopVM.descriptor,
                serializer: serializer,
                deserializer: deserializer,
                options: options,
                onResponse: handleResponse
            )
        }
    }
}

// MARK: - Convenience helpers for ClientProtocol


extension PodShim.ClientProtocol {
    public func status<Result>(
        request: GRPCCore.ClientRequest<ShimV1_StatusRequest>,
        options: GRPCCore.CallOptions = .defaults,
        onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatusResponse>) async throws -> Result = { try $0.message }
    ) async throws -> Result where Result: Sendable {
        try await self.status(
            request: request,
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StatusRequest>(),
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StatusResponse>(),
            options: options,
            onResponse: handleResponse
        )
    }

    public func status(
        _ message: ShimV1_StatusRequest = .init(),
        metadata: GRPCCore.Metadata = [:],
        options: GRPCCore.CallOptions = .defaults
    ) async throws -> ShimV1_StatusResponse {
        try await self.status(
            request: GRPCCore.ClientRequest(message: message, metadata: metadata),
            options: options
        )
    }

    public func stopVM<Result>(
        request: GRPCCore.ClientRequest<ShimV1_StopVMRequest>,
        options: GRPCCore.CallOptions = .defaults,
        onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StopVMResponse>) async throws -> Result = { try $0.message }
    ) async throws -> Result where Result: Sendable {
        try await self.stopVM(
            request: request,
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StopVMRequest>(),
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StopVMResponse>(),
            options: options,
            onResponse: handleResponse
        )
    }

    public func stopVM(
        _ message: ShimV1_StopVMRequest,
        metadata: GRPCCore.Metadata = [:],
        options: GRPCCore.CallOptions = .defaults
    ) async throws -> ShimV1_StopVMResponse {
        try await self.stopVM(
            request: GRPCCore.ClientRequest(message: message, metadata: metadata),
            options: options
        )
    }
}
