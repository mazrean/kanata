// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "kanata",
    platforms: [
        .macOS("26.0"),
    ],
    products: [
        // Main executables
        .executable(name: "kanata", targets: ["kanata"]),
        .executable(name: "kanata-pod-shim", targets: ["kanata-pod-shim"]),

        // Spike executables (ADR-0007: removed after spike evaluation)
        .executable(name: "spike-s1-pod", targets: ["spike-s1-pod"]),
        .executable(name: "spike-s2-gateway", targets: ["spike-s2-gateway"]),
        .executable(name: "spike-s3-exec-server", targets: ["spike-s3-exec-server"]),
        .executable(name: "spike-s4-parent", targets: ["spike-s4-parent"]),
        .executable(name: "spike-s4-shim", targets: ["spike-s4-shim"]),

        // Libraries
        .library(name: "KanataCore", targets: ["KanataCore"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/apple/containerization.git",
            exact: "0.33.4"
        ),
        .package(
            url: "https://github.com/swiftkube/client.git",
            .upToNextMinor(from: "0.26.0")
        ),
        .package(
            url: "https://github.com/swiftkube/model.git",
            .upToNextMinor(from: "0.19.0")
        ),
        .package(
            url: "https://github.com/hummingbird-project/hummingbird.git",
            from: "2.24.0"
        ),
        .package(
            url: "https://github.com/hummingbird-project/hummingbird-websocket.git",
            from: "2.7.0"
        ),
        .package(
            url: "https://github.com/apple/swift-log.git",
            from: "1.10.1"
        ),
        .package(
            url: "https://github.com/apple/swift-metrics.git",
            from: "2.7.1"
        ),
        .package(
            url: "https://github.com/apple/swift-argument-parser.git",
            from: "1.7.0"
        ),
        // gRPC: used for kanata ↔ kanata-pod-shim IPC (UDS gRPC, added in S4)
        .package(
            url: "https://github.com/grpc/grpc-swift-2.git",
            exact: "2.4.1"
        ),
        .package(
            url: "https://github.com/grpc/grpc-swift-nio-transport.git",
            exact: "2.8.0"
        ),
        .package(
            url: "https://github.com/grpc/grpc-swift-protobuf.git",
            exact: "2.4.0"
        ),
    ],
    targets: [

        // MARK: - Core library

        .target(
            name: "KanataCore",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/KanataCore"
        ),

        // MARK: - Controller / Runtime libraries (stubs, implemented in M1+)

        .target(
            name: "NodeController",
            dependencies: [
                "KanataCore",
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/NodeController"
        ),
        .target(
            name: "PodController",
            dependencies: [
                "KanataCore",
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/PodController"
        ),
        .target(
            name: "PodRuntime",
            dependencies: [
                "KanataCore",
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/PodRuntime"
        ),
        .target(
            name: "KubeletServer",
            dependencies: [
                "KanataCore",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/KubeletServer"
        ),
        .target(
            name: "GatewayVM",
            dependencies: [
                "KanataCore",
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/GatewayVM"
        ),

        // MARK: - Shim IPC API (hand-written gRPC stubs from shim.proto; added in S4)

        .target(
            name: "KanataShimAPI",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
            ],
            path: "Sources/KanataShimAPI"
        ),

        // MARK: - Main executables

        .executableTarget(
            name: "kanata",
            dependencies: [
                "KanataCore",
                "NodeController",
                "PodController",
                "PodRuntime",
                "KubeletServer",
                "GatewayVM",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/kanata"
        ),
        .executableTarget(
            name: "kanata-pod-shim",
            dependencies: [
                "KanataCore",
                "KanataShimAPI",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/kanata-pod-shim"
        ),

        // MARK: - Spikes (ADR-0007: delete targets after evaluation)

        .target(
            name: "SpikeSupport",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/SpikeSupport"
        ),
        .executableTarget(
            name: "spike-s1-pod",
            dependencies: [
                "KanataCore",
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s1-pod"
        ),
        .executableTarget(
            name: "spike-s2-gateway",
            dependencies: [
                "KanataCore",
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s2-gateway"
        ),
        .executableTarget(
            name: "spike-s3-exec-server",
            dependencies: [
                "KubeletServer",
                "SpikeSupport",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTLS", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s3-exec-server"
        ),
        .executableTarget(
            name: "spike-s4-parent",
            dependencies: [
                "SpikeSupport",
                "KanataShimAPI",
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s4-parent"
        ),
        .executableTarget(
            name: "spike-s4-shim",
            dependencies: [
                "KanataCore",
                "SpikeSupport",
                "KanataShimAPI",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s4-shim"
        ),

        // MARK: - Tests

        .testTarget(
            name: "KanataCoreTests",
            dependencies: [
                "KanataCore",
            ],
            path: "Tests/KanataCoreTests"
        ),
        .testTarget(
            name: "KubeletServerTests",
            dependencies: [
                "KubeletServer",
            ],
            path: "Tests/KubeletServerTests"
        ),
    ]
)
