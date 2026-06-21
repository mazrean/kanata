import Foundation

// MARK: - ExecParams

/// Execution parameters received by KubeletServer from /exec and /attach endpoints.
public struct ExecParams: Sendable {
    /// Target container ID (= Kubernetes container name)
    public let containerName: String
    /// Command and arguments to execute (corresponds to kubectl exec --command / -c)
    public let command: [String]
    /// Whether to allocate a PTY (kubectl exec -t / -it)
    public let tty: Bool
    /// Whether to attach stdin
    public let stdin: Bool
    /// Whether to attach stdout
    public let stdout: Bool
    /// Whether to attach stderr
    public let stderr: Bool

    public init(
        containerName: String,
        command: [String],
        tty: Bool = false,
        stdin: Bool = true,
        stdout: Bool = true,
        stderr: Bool = true
    ) {
        self.containerName = containerName
        self.command = command
        self.tty = tty
        self.stdin = stdin
        self.stdout = stdout
        self.stderr = stderr
    }
}

// MARK: - ExecServerEvent

/// Downstream (server → client) events for the shim Exec RPC.
public enum ExecServerEvent: Sendable {
    case stdout(Data)
    case stderr(Data)
    case exitCode(Int32)
}

// MARK: - ExecClientEvent

/// Upstream (client → server) events that KubeletServer receives from WebSocket and forwards to the shim.
public enum ExecClientEvent: Sendable {
    case stdin(Data)
    case resize(rows: UInt32, cols: UInt32)
    case stdinClose
}

// MARK: - ExecSession

/// Abstracts a shim Exec RPC session.
///
/// - `serverEvents`: AsyncStream that delivers output from the shim (stdout / stderr / exit code).
/// - `send(_:)`: Sends stdin / resize / stdinClose events to the shim.
/// - `cancel()`: Forcibly terminates the session (e.g., on client disconnect).
public protocol ExecSession: Sendable {
    /// Streams output events from the shim. Terminates after receiving an exit code.
    var serverEvents: AsyncStream<ExecServerEvent> { get }

    /// Sends a client-side event to the shim.
    func send(_ event: ExecClientEvent) async

    /// Cancels the session (kills the shim process).
    func cancel() async
}

// MARK: - ExecRunner

/// Protocol used by KubeletServer to call the shim Exec RPC from /exec and /attach endpoints.
///
/// Implemented by `PodRuntime` and dependency-injected into KubeletServer via KanataCore.
/// Same pattern as PodLogIndex.
public protocol ExecRunner: Sendable {
    /// Starts an exec session against the shim with the given UID.
    /// Returns `nil` if the shim is not found.
    func startExec(podUID: String, params: ExecParams) async throws -> (any ExecSession)?
}
