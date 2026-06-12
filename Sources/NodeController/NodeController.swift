import KanataCore
import Logging

/// Stub — full implementation in M1.
public actor NodeController {
    private let env: BootEnvironment
    private let logger: Logger

    public init(env: BootEnvironment) {
        self.env = env
        self.logger = env.logger
    }
}
