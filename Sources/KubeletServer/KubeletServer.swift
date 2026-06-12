import KanataCore
import Logging

/// Stub — full implementation in S3/M1.
/// Will serve HTTPS :10250 with v5.channel.k8s.io WebSocket exec support.
public actor KubeletServer {
    private let env: BootEnvironment
    private let logger: Logger

    public init(env: BootEnvironment) {
        self.env = env
        self.logger = env.logger
    }
}
