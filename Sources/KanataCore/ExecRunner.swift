import Foundation

// MARK: - ExecParams

/// KubeletServer が /exec, /attach エンドポイントから受け取る実行パラメータ。
public struct ExecParams: Sendable {
    /// 対象コンテナ ID (= K8s container name)
    public let containerName: String
    /// 実行するコマンドとその引数 (kubectl exec の --command/-c に対応)
    public let command: [String]
    /// PTY を割り当てるか (kubectl exec -t / -it)
    public let tty: Bool
    /// stdin を接続するか
    public let stdin: Bool
    /// stdout を接続するか
    public let stdout: Bool
    /// stderr を接続するか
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

/// shim Exec RPC の下り(サーバ→クライアント)イベント。
public enum ExecServerEvent: Sendable {
    case stdout(Data)
    case stderr(Data)
    case exitCode(Int32)
}

// MARK: - ExecClientEvent

/// KubeletServer が WebSocket から受け取り shim に転送する上り(クライアント→サーバ)イベント。
public enum ExecClientEvent: Sendable {
    case stdin(Data)
    case resize(rows: UInt32, cols: UInt32)
    case stdinClose
}

// MARK: - ExecSession

/// shim Exec RPC のセッションを抽象化する。
///
/// - `serverEvents`: shim からの出力(stdout / stderr / exit code)を流す AsyncStream。
/// - `send(_:)`: stdin / resize / stdinClose を shim に送る。
/// - `cancel()`: セッションを強制終了する(クライアント切断時など)。
public protocol ExecSession: Sendable {
    /// shim からの出力イベントを流す。exit code を受信したら終了する。
    var serverEvents: AsyncStream<ExecServerEvent> { get }

    /// クライアント側イベントを shim に送る。
    func send(_ event: ExecClientEvent) async

    /// セッションをキャンセルする(shim プロセスを kill)。
    func cancel() async
}

// MARK: - ExecRunner

/// KubeletServer が /exec + /attach エンドポイントで shim Exec RPC を呼ぶためのプロトコル。
///
/// `PodRuntime` が実装し、KanataCore を介して KubeletServer に依存注入する。
/// PodLogIndex と同じパターン。
public protocol ExecRunner: Sendable {
    /// 指定 UID の shim に対して exec セッションを開始する。
    /// shim が見つからなければ `nil` を返す。
    func startExec(podUID: String, params: ExecParams) async throws -> (any ExecSession)?
}
