import HummingbirdCore
import Logging
import NIOCore
import NIOSSL

// MARK: - PeerCertCaptureTLSChannel
//
// M12 WS peer cert 修正: kubectl exec は HTTP 接続とは別の TCP 接続で WebSocket を張る。
// HTTP1Channel.Configuration.additionalChannelHandlers は HTTP サブパイプライン専用であり、
// WS upgrade 接続には適用されない。そのため WS 接続で peer cert を捕捉できなかった。
//
// 解決策: TLS レイヤーは HTTP/WS 分岐より前に全接続をラップする。
// 標準の NIOSSLServerHandler を TLS handler として使い、その直後に
// PeerCertCaptureHandler を pipeline に追加することで、HTTP・WS 両接続の
// handshake 完了時に peer cert を捕捉できる。
//
// optionalVerification との共存:
// _makeSSLServerHandler(additionalPeerCertificateVerificationCallback:) は
// client cert REQUIRED 前提の実装(cert なし接続で preconditionFailure)。
// optionalVerification(cert なし接続を 401/素通しで扱う)が必要な kanata では使えない。
// → 通常の NIOSSLServerHandler + PeerCertCaptureHandler(handlerAdded で capture)を採用。
//
// sslContextCallback(hot-swap)との共存: NIOSSLContext に sslContextCallback が
// 含まれた状態で NIOSSLServerHandler に渡すため、両機能は独立して動作する。

/// TLS + peer cert 捕捉を行うカスタム `ServerChildChannel`。
///
/// Hummingbird 標準の `TLSChannel` は `HTTP1Channel.Configuration.additionalChannelHandlers`
/// しか持たず、WS upgrade 接続に適用されない。このラッパーは TLS handler と
/// `PeerCertCaptureHandler` を同一 pipeline に配置することで、HTTP・WS 両接続を確実にカバーする。
struct PeerCertCaptureTLSChannel<BaseChannel: ServerChildChannel>: ServerChildChannel {
    typealias Value = BaseChannel.Value

    private let sslContext: NIOSSLContext
    private let baseChannel: BaseChannel
    private let logger: Logger

    /// - Parameters:
    ///   - baseChannel: 下位チャンネル(`HTTP1WebSocketUpgradeChannel` など)。
    ///   - tlsConfiguration: TLS 設定。`sslContextCallback` を含む場合も正しく動作する。
    ///   - logger: ログ出力先。
    init(_ baseChannel: BaseChannel, tlsConfiguration: TLSConfiguration, logger: Logger) throws {
        self.sslContext = try NIOSSLContext(configuration: tlsConfiguration)
        self.baseChannel = baseChannel
        self.logger = logger
    }

    /// 子チャンネルの pipeline に TLS handler と peer cert capture handler を順に差し込む。
    @inlinable
    func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
        let captureLogger = self.logger
        let sslContext = self.sslContext
        return channel.eventLoop.makeCompletedFuture {
            // 1. TLS handler: optionalVerification + trustRoots は sslContext に含まれている。
            //    cert なし接続も安全に通す(preconditionFailure なし)。
            try channel.pipeline.syncOperations.addHandler(
                NIOSSLServerHandler(context: sslContext)
            )
            // 2. PeerCertCaptureHandler: handlerAdded 時点で TLS handshake は完了しており
            //    nioSSL_peerCertificate() が cert を返す(ある場合のみ)。
            //    remoteAddress をキーに globalPeerCertStore へ格納。
            //    cert なし接続は nil を格納し「cert なし」として扱われる。
            try channel.pipeline.syncOperations.addHandler(
                PeerCertCaptureHandler(logger: captureLogger)
            )
        }.flatMap {
            self.baseChannel.setup(channel: channel, logger: logger)
        }
    }

    @inlinable
    func handle(value: BaseChannel.Value, logger: Logging.Logger) async {
        await self.baseChannel.handle(value: value, logger: logger)
    }
}

extension PeerCertCaptureTLSChannel: HTTPChannelHandler where BaseChannel: HTTPChannelHandler {
    var responder: HTTPChannelHandler.Responder {
        self.baseChannel.responder
    }
}
