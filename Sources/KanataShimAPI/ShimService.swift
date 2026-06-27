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
        public enum CreatePod: Sendable {
            public typealias Input = ShimV1_CreatePodRequest
            public typealias Output = ShimV1_CreatePodResponse
            public static let descriptor = GRPCCore.MethodDescriptor(
                service: PodShim.descriptor,
                method: "CreatePod",
                type: .unary
            )
        }
        public enum Status: Sendable {
            public typealias Input = ShimV1_StatusRequest
            public typealias Output = ShimV1_StatusResponse
            public static let descriptor = GRPCCore.MethodDescriptor(
                service: PodShim.descriptor,
                method: "Status",
                type: .unary
            )
        }
        public enum StopPod: Sendable {
            public typealias Input = ShimV1_StopPodRequest
            public typealias Output = ShimV1_StopPodResponse
            public static let descriptor = GRPCCore.MethodDescriptor(
                service: PodShim.descriptor,
                method: "StopPod",
                type: .unary
            )
        }
        public enum Exec: Sendable {
            public typealias Input = ShimV1_ExecClientMessage
            public typealias Output = ShimV1_ExecServerMessage
            public static let descriptor = GRPCCore.MethodDescriptor(
                service: PodShim.descriptor,
                method: "Exec",
                type: .bidirectionalStreaming
            )
        }
        public enum Statistics: Sendable {
            public typealias Input = ShimV1_StatisticsRequest
            public typealias Output = ShimV1_StatisticsResponse
            public static let descriptor = GRPCCore.MethodDescriptor(
                service: PodShim.descriptor,
                method: "Statistics",
                type: .unary
            )
        }
        public static let descriptors: [GRPCCore.MethodDescriptor] = [
            CreatePod.descriptor,
            Status.descriptor,
            StopPod.descriptor,
            Exec.descriptor,
            Statistics.descriptor,
        ]
    }
}

// MARK: - Server protocols

extension PodShim {
    public protocol StreamingServiceProtocol: GRPCCore.RegistrableRPCService {
        func createPod(
            request: GRPCCore.StreamingServerRequest<ShimV1_CreatePodRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_CreatePodResponse>

        func status(
            request: GRPCCore.StreamingServerRequest<ShimV1_StatusRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StatusResponse>

        func stopPod(
            request: GRPCCore.StreamingServerRequest<ShimV1_StopPodRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StopPodResponse>

        func exec(
            request: GRPCCore.StreamingServerRequest<ShimV1_ExecClientMessage>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_ExecServerMessage>

        func statistics(
            request: GRPCCore.StreamingServerRequest<ShimV1_StatisticsRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StatisticsResponse>
    }

    public protocol ServiceProtocol: PodShim.StreamingServiceProtocol {
        func createPod(
            request: GRPCCore.ServerRequest<ShimV1_CreatePodRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.ServerResponse<ShimV1_CreatePodResponse>

        func status(
            request: GRPCCore.ServerRequest<ShimV1_StatusRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.ServerResponse<ShimV1_StatusResponse>

        func stopPod(
            request: GRPCCore.ServerRequest<ShimV1_StopPodRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.ServerResponse<ShimV1_StopPodResponse>

        func statistics(
            request: GRPCCore.ServerRequest<ShimV1_StatisticsRequest>,
            context: GRPCCore.ServerContext
        ) async throws -> GRPCCore.ServerResponse<ShimV1_StatisticsResponse>
    }

    public protocol SimpleServiceProtocol: PodShim.ServiceProtocol {
        func createPod(
            request: ShimV1_CreatePodRequest,
            context: GRPCCore.ServerContext
        ) async throws -> ShimV1_CreatePodResponse

        func status(
            request: ShimV1_StatusRequest,
            context: GRPCCore.ServerContext
        ) async throws -> ShimV1_StatusResponse

        func stopPod(
            request: ShimV1_StopPodRequest,
            context: GRPCCore.ServerContext
        ) async throws -> ShimV1_StopPodResponse

        func statistics(
            request: ShimV1_StatisticsRequest,
            context: GRPCCore.ServerContext
        ) async throws -> ShimV1_StatisticsResponse
    }
}

// MARK: - Default implementations (streaming → unary → simple)

extension PodShim.StreamingServiceProtocol {
    public func registerMethods<Transport>(with router: inout GRPCCore.RPCRouter<Transport>)
    where Transport: GRPCCore.ServerTransport {
        router.registerHandler(
            forMethod: PodShim.Method.CreatePod.descriptor,
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_CreatePodRequest>(),
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_CreatePodResponse>(),
            handler: { req, ctx in try await self.createPod(request: req, context: ctx) }
        )
        router.registerHandler(
            forMethod: PodShim.Method.Status.descriptor,
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StatusRequest>(),
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StatusResponse>(),
            handler: { req, ctx in try await self.status(request: req, context: ctx) }
        )
        router.registerHandler(
            forMethod: PodShim.Method.StopPod.descriptor,
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StopPodRequest>(),
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StopPodResponse>(),
            handler: { req, ctx in try await self.stopPod(request: req, context: ctx) }
        )
        router.registerHandler(
            forMethod: PodShim.Method.Exec.descriptor,
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_ExecClientMessage>(),
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_ExecServerMessage>(),
            handler: { req, ctx in try await self.exec(request: req, context: ctx) }
        )
        router.registerHandler(
            forMethod: PodShim.Method.Statistics.descriptor,
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StatisticsRequest>(),
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StatisticsResponse>(),
            handler: { req, ctx in try await self.statistics(request: req, context: ctx) }
        )
    }
}

extension PodShim.ServiceProtocol {
    public func createPod(
        request: GRPCCore.StreamingServerRequest<ShimV1_CreatePodRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_CreatePodResponse> {
        GRPCCore.StreamingServerResponse(
            single: try await self.createPod(
                request: GRPCCore.ServerRequest(stream: request),
                context: context
            )
        )
    }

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

    public func stopPod(
        request: GRPCCore.StreamingServerRequest<ShimV1_StopPodRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StopPodResponse> {
        GRPCCore.StreamingServerResponse(
            single: try await self.stopPod(
                request: GRPCCore.ServerRequest(stream: request),
                context: context
            )
        )
    }

    public func statistics(
        request: GRPCCore.StreamingServerRequest<ShimV1_StatisticsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_StatisticsResponse> {
        GRPCCore.StreamingServerResponse(
            single: try await self.statistics(
                request: GRPCCore.ServerRequest(stream: request),
                context: context
            )
        )
    }
}

extension PodShim.SimpleServiceProtocol {
    public func createPod(
        request: GRPCCore.ServerRequest<ShimV1_CreatePodRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<ShimV1_CreatePodResponse> {
        GRPCCore.ServerResponse(
            message: try await self.createPod(request: request.message, context: context),
            metadata: [:]
        )
    }

    public func status(
        request: GRPCCore.ServerRequest<ShimV1_StatusRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<ShimV1_StatusResponse> {
        GRPCCore.ServerResponse(
            message: try await self.status(request: request.message, context: context),
            metadata: [:]
        )
    }

    public func stopPod(
        request: GRPCCore.ServerRequest<ShimV1_StopPodRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<ShimV1_StopPodResponse> {
        GRPCCore.ServerResponse(
            message: try await self.stopPod(request: request.message, context: context),
            metadata: [:]
        )
    }

    public func statistics(
        request: GRPCCore.ServerRequest<ShimV1_StatisticsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<ShimV1_StatisticsResponse> {
        GRPCCore.ServerResponse(
            message: try await self.statistics(request: request.message, context: context),
            metadata: [:]
        )
    }
}

// MARK: - Client

extension PodShim {
    public protocol ClientProtocol: Sendable {
        func createPod<Result>(
            request: GRPCCore.ClientRequest<ShimV1_CreatePodRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_CreatePodRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_CreatePodResponse>,
            options: GRPCCore.CallOptions,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_CreatePodResponse>) async throws -> Result
        ) async throws -> Result where Result: Sendable

        func status<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StatusRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StatusRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StatusResponse>,
            options: GRPCCore.CallOptions,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatusResponse>) async throws -> Result
        ) async throws -> Result where Result: Sendable

        func stopPod<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StopPodRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StopPodRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StopPodResponse>,
            options: GRPCCore.CallOptions,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StopPodResponse>) async throws -> Result
        ) async throws -> Result where Result: Sendable

        func exec<Result>(
            request: GRPCCore.StreamingClientRequest<ShimV1_ExecClientMessage>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_ExecClientMessage>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_ExecServerMessage>,
            options: GRPCCore.CallOptions,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.StreamingClientResponse<ShimV1_ExecServerMessage>) async throws -> Result
        ) async throws -> Result where Result: Sendable

        func statistics<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StatisticsRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StatisticsRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StatisticsResponse>,
            options: GRPCCore.CallOptions,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatisticsResponse>) async throws -> Result
        ) async throws -> Result where Result: Sendable
    }

    public struct Client<Transport>: ClientProtocol where Transport: GRPCCore.ClientTransport {
        private let client: GRPCCore.GRPCClient<Transport>

        public init(wrapping client: GRPCCore.GRPCClient<Transport>) {
            self.client = client
        }

        public func exec<Result>(
            request: GRPCCore.StreamingClientRequest<ShimV1_ExecClientMessage>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_ExecClientMessage>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_ExecServerMessage>,
            options: GRPCCore.CallOptions = .defaults,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.StreamingClientResponse<ShimV1_ExecServerMessage>) async throws -> Result
        ) async throws -> Result where Result: Sendable {
            try await self.client.bidirectionalStreaming(
                request: request,
                descriptor: PodShim.Method.Exec.descriptor,
                serializer: serializer,
                deserializer: deserializer,
                options: options,
                onResponse: handleResponse
            )
        }

        public func createPod<Result>(
            request: GRPCCore.ClientRequest<ShimV1_CreatePodRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_CreatePodRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_CreatePodResponse>,
            options: GRPCCore.CallOptions = .defaults,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_CreatePodResponse>) async throws -> Result = {
                try $0.message
            }
        ) async throws -> Result where Result: Sendable {
            try await self.client.unary(
                request: request,
                descriptor: PodShim.Method.CreatePod.descriptor,
                serializer: serializer,
                deserializer: deserializer,
                options: options,
                onResponse: handleResponse
            )
        }

        public func status<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StatusRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StatusRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StatusResponse>,
            options: GRPCCore.CallOptions = .defaults,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatusResponse>) async throws -> Result = {
                try $0.message
            }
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

        public func stopPod<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StopPodRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StopPodRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StopPodResponse>,
            options: GRPCCore.CallOptions = .defaults,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StopPodResponse>) async throws -> Result = {
                try $0.message
            }
        ) async throws -> Result where Result: Sendable {
            try await self.client.unary(
                request: request,
                descriptor: PodShim.Method.StopPod.descriptor,
                serializer: serializer,
                deserializer: deserializer,
                options: options,
                onResponse: handleResponse
            )
        }

        public func statistics<Result>(
            request: GRPCCore.ClientRequest<ShimV1_StatisticsRequest>,
            serializer: some GRPCCore.MessageSerializer<ShimV1_StatisticsRequest>,
            deserializer: some GRPCCore.MessageDeserializer<ShimV1_StatisticsResponse>,
            options: GRPCCore.CallOptions = .defaults,
            onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatisticsResponse>) async throws -> Result = {
                try $0.message
            }
        ) async throws -> Result where Result: Sendable {
            try await self.client.unary(
                request: request,
                descriptor: PodShim.Method.Statistics.descriptor,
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
    public func exec<Result>(
        request: GRPCCore.StreamingClientRequest<ShimV1_ExecClientMessage>,
        options: GRPCCore.CallOptions = .defaults,
        onResponse handleResponse: @Sendable @escaping (GRPCCore.StreamingClientResponse<ShimV1_ExecServerMessage>) async throws -> Result
    ) async throws -> Result where Result: Sendable {
        try await self.exec(
            request: request,
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_ExecClientMessage>(),
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_ExecServerMessage>(),
            options: options,
            onResponse: handleResponse
        )
    }
}

extension PodShim.ClientProtocol {
    public func createPod<Result>(
        request: GRPCCore.ClientRequest<ShimV1_CreatePodRequest>,
        options: GRPCCore.CallOptions = .defaults,
        onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_CreatePodResponse>) async throws -> Result = { try $0.message }
    ) async throws -> Result where Result: Sendable {
        try await self.createPod(
            request: request,
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_CreatePodRequest>(),
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_CreatePodResponse>(),
            options: options,
            onResponse: handleResponse
        )
    }

    public func createPod(
        _ message: ShimV1_CreatePodRequest,
        metadata: GRPCCore.Metadata = [:],
        options: GRPCCore.CallOptions = .defaults
    ) async throws -> ShimV1_CreatePodResponse {
        try await self.createPod(
            request: GRPCCore.ClientRequest(message: message, metadata: metadata),
            options: options
        )
    }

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

    public func stopPod<Result>(
        request: GRPCCore.ClientRequest<ShimV1_StopPodRequest>,
        options: GRPCCore.CallOptions = .defaults,
        onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StopPodResponse>) async throws -> Result = { try $0.message }
    ) async throws -> Result where Result: Sendable {
        try await self.stopPod(
            request: request,
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StopPodRequest>(),
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StopPodResponse>(),
            options: options,
            onResponse: handleResponse
        )
    }

    public func stopPod(
        _ message: ShimV1_StopPodRequest,
        metadata: GRPCCore.Metadata = [:],
        options: GRPCCore.CallOptions = .defaults
    ) async throws -> ShimV1_StopPodResponse {
        try await self.stopPod(
            request: GRPCCore.ClientRequest(message: message, metadata: metadata),
            options: options
        )
    }

    public func statistics<Result>(
        request: GRPCCore.ClientRequest<ShimV1_StatisticsRequest>,
        options: GRPCCore.CallOptions = .defaults,
        onResponse handleResponse: @Sendable @escaping (GRPCCore.ClientResponse<ShimV1_StatisticsResponse>) async throws -> Result = {
            try $0.message
        }
    ) async throws -> Result where Result: Sendable {
        try await self.statistics(
            request: request,
            serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_StatisticsRequest>(),
            deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_StatisticsResponse>(),
            options: options,
            onResponse: handleResponse
        )
    }

    public func statistics(
        _ message: ShimV1_StatisticsRequest = .init(),
        metadata: GRPCCore.Metadata = [:],
        options: GRPCCore.CallOptions = .defaults
    ) async throws -> ShimV1_StatisticsResponse {
        try await self.statistics(
            request: GRPCCore.ClientRequest(message: message, metadata: metadata),
            options: options
        )
    }
}
