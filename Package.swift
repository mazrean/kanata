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
        .executable(name: "kanata-netd", targets: ["kanata-netd"]),

        // Spike executables (ADR-0007: removed after spike evaluation)
        .executable(name: "spike-s1-pod", targets: ["spike-s1-pod"]),
        .executable(name: "spike-s3-exec-server", targets: ["spike-s3-exec-server"]),
        .executable(name: "spike-s4-parent", targets: ["spike-s4-parent"]),
        .executable(name: "spike-s4-shim", targets: ["spike-s4-shim"]),
        .executable(name: "spike-s5-proc-a", targets: ["spike-s5-proc-a"]),
        .executable(name: "spike-s5-proc-b", targets: ["spike-s5-proc-b"]),
        .executable(name: "spike-s5-proc-net", targets: ["spike-s5-proc-net"]),
        .executable(name: "spike-xpc-gate", targets: ["spike-xpc-gate"]),
        .executable(name: "spike-two-shim", targets: ["spike-two-shim"]),
        .executable(name: "spike-vmnet-bridge", targets: ["spike-vmnet-bridge"]),
        .executable(name: "spike-m23-vmnet-census", targets: ["spike-m23-vmnet-census"]),

        // Libraries
        .library(name: "KanataCore", targets: ["KanataCore"]),
        .library(name: "NetdXPC", targets: ["NetdXPC"]),
        .library(name: "VmnetSupport", targets: ["VmnetSupport"]),
        .library(name: "PodHost", targets: ["PodHost"]),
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
            url: "https://github.com/swift-server/async-http-client.git",
            .upToNextMajor(from: "1.29.1")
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
        .package(
            url: "https://github.com/apple/swift-nio-extras.git",
            from: "1.34.1"
        ),
        // YAML parsing for static pod manifests (M13). Already a transitive dep via swiftkube/client.
        .package(
            url: "https://github.com/jpsim/Yams.git",
            .upToNextMajor(from: "5.4.0")
        ),
        // PKI generation (M20). swift-certificates provides X.509 cert building; swift-crypto/_CryptoExtras provides RSA 2048.
        .package(
            url: "https://github.com/apple/swift-certificates.git",
            from: "1.0.0"
        ),
        .package(
            url: "https://github.com/apple/swift-crypto.git",
            from: "3.0.0"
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
            name: "NetdXPC",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/NetdXPC"
        ),

        .target(
            name: "KanataCore",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/KanataCore"
        ),

        // MARK: - VmnetSupport (M23 Stage A: vmnet network 所有ライブラリ)

        .target(
            name: "VmnetSupport",
            dependencies: [],
            path: "Sources/VmnetSupport",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),

        // MARK: - PodHost (M23 Stage A: per-pod VM スーパバイザ核ライブラリ)

        .target(
            name: "PodHost",
            dependencies: [
                "KanataCore",
                "KanataShimAPI",
                "NetdXPC",
                "VmnetSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/PodHost",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),

        // MARK: - Controller / Runtime libraries (stubs, implemented in M1+)

        .target(
            name: "NodeController",
            dependencies: [
                "KanataCore",
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/NodeController"
        ),
        .target(
            name: "StaticPodSource",
            dependencies: [
                "KanataCore",
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Sources/StaticPodSource"
        ),
        .target(
            name: "PodController",
            dependencies: [
                "KanataCore",
                "PodRuntime",
                "StaticPodSource",
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/PodController"
        ),
        .target(
            name: "PodRuntime",
            dependencies: [
                "KanataCore",
                "KanataShimAPI",
                "PodHost",
                "VmnetSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/PodRuntime",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),
        .target(
            name: "KubeletServer",
            dependencies: [
                "KanataCore",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTLS", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "NIOExtras", package: "swift-nio-extras"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/KubeletServer"
        ),
        .target(
            name: "GatewayVM",
            dependencies: [
                "KanataCore",
                "KanataShimAPI",
                "PodRuntime",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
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

        // MARK: - ClusterManager (ADR-0021: F-0 — per-cluster パス・メタデータ)

        .target(
            name: "ClusterManager",
            dependencies: [
                "NetdXPC",
                "ControlPlane",
                "KanataCore",
            ],
            path: "Sources/ClusterManager"
        ),

        // MARK: - Main executables

        .target(
            name: "ControlPlane",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Sources/ControlPlane",
            resources: [
                .copy("Resources/control-plane"),
            ]
        ),

        .executableTarget(
            name: "kanata",
            dependencies: [
                "KanataCore",
                "NetdXPC",
                "NodeController",
                "PodController",
                "PodRuntime",
                "KubeletServer",
                "GatewayVM",
                "StaticPodSource",
                "ControlPlane",
                "ClusterManager",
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
                "NetdXPC",
                "PodHost",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/kanata-pod-shim",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),
        .executableTarget(
            name: "kanata-netd",
            dependencies: [
                "NetdXPC",
                "VmnetSupport",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/kanata-netd",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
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
        .executableTarget(
            name: "spike-s5-proc-a",
            dependencies: [
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s5-proc-a",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),
        .executableTarget(
            name: "spike-s5-proc-b",
            dependencies: [
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s5-proc-b",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),
        .executableTarget(
            name: "spike-s5-proc-net",
            dependencies: [
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-s5-proc-net",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),
        .executableTarget(
            name: "spike-xpc-gate",
            dependencies: [
                "NetdXPC",
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-xpc-gate",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),
        .executableTarget(
            name: "spike-two-shim",
            dependencies: [
                "KanataShimAPI",
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-two-shim"
        ),
        .executableTarget(
            name: "spike-vmnet-bridge",
            dependencies: [
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-vmnet-bridge",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),
        .executableTarget(
            name: "spike-m23-vmnet-census",
            dependencies: [
                "SpikeSupport",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/spikes/spike-m23-vmnet-census",
            linkerSettings: [
                .linkedFramework("vmnet"),
            ]
        ),


        // MARK: - Tests

        .testTarget(
            name: "ClusterManagerTests",
            dependencies: [
                "ClusterManager",
            ],
            path: "Tests/ClusterManagerTests"
        ),
        .testTarget(
            name: "KanataCoreTests",
            dependencies: [
                "KanataCore",
            ],
            path: "Tests/KanataCoreTests"
        ),
        .testTarget(
            name: "NodeControllerTests",
            dependencies: [
                "KanataCore",
                "NodeController",
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Tests/NodeControllerTests"
        ),
        .testTarget(
            name: "KubeletServerTests",
            dependencies: [
                "KubeletServer",
            ],
            path: "Tests/KubeletServerTests"
        ),
        .testTarget(
            name: "PodControllerTests",
            dependencies: [
                "KanataCore",
                "PodController",
                "PodRuntime",
                .product(name: "SwiftkubeClient", package: "client"),
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Tests/PodControllerTests"
        ),
        .testTarget(
            name: "PodRuntimeTests",
            dependencies: [
                "PodRuntime",
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Tests/PodRuntimeTests"
        ),
        .testTarget(
            name: "GatewayVMTests",
            dependencies: [
                "GatewayVM",
                "PodRuntime",
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Tests/GatewayVMTests"
        ),
        .testTarget(
            name: "StaticPodSourceTests",
            dependencies: [
                "StaticPodSource",
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Tests/StaticPodSourceTests"
        ),
        .testTarget(
            name: "ControlPlaneTests",
            dependencies: [
                "ControlPlane",
                "StaticPodSource",
                .product(name: "SwiftkubeModel", package: "model"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Tests/ControlPlaneTests"
        ),
    ]
)
