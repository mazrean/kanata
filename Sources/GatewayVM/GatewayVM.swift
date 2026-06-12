import KanataCore
import Logging

/// Stub — full implementation in M2.
/// Will manage the shared gateway Linux VM that runs kube-proxy and CoreDNS for ClusterIP/DNS.
public actor GatewayVM {
    private let env: BootEnvironment
    private let logger: Logger

    public init(env: BootEnvironment) {
        self.env = env
        self.logger = env.logger
    }
}
