import HummingbirdCore
import Logging
import NIOCore
import NIOSSL

// MARK: - PeerCertCaptureTLSChannel
//
// M12 WS peer cert fix: kubectl exec opens a separate TCP connection for WebSocket.
// HTTP1Channel.Configuration.additionalChannelHandlers is only for the HTTP sub-pipeline
// and is not applied to WS upgrade connections. As a result, peer cert could not be captured on WS.
//
// Solution: the TLS layer wraps all connections before the HTTP/WS split.
// By using the standard NIOSSLServerHandler as the TLS handler and adding
// PeerCertCaptureHandler immediately after, peer cert can be captured at handshake completion
// for both HTTP and WS connections.
//
// Coexistence with optionalVerification:
// _makeSSLServerHandler(additionalPeerCertificateVerificationCallback:) assumes client cert is REQUIRED
// (causes preconditionFailure when no cert is present).
// kanata needs optionalVerification (treat no-cert connections as 401/pass-through), so this is not usable.
// → Using standard NIOSSLServerHandler + PeerCertCaptureHandler (captures at handlerAdded).
//
// Coexistence with sslContextCallback (hot-swap): since NIOSSLContext already contains
// the sslContextCallback when passed to NIOSSLServerHandler, both features work independently.

/// Custom `ServerChildChannel` that handles TLS and peer cert capture.
///
/// The standard Hummingbird `TLSChannel` only supports `HTTP1Channel.Configuration.additionalChannelHandlers`
/// and does not apply them to WS upgrade connections. This wrapper places the TLS handler and
/// `PeerCertCaptureHandler` in the same pipeline, reliably covering both HTTP and WS connections.
struct PeerCertCaptureTLSChannel<BaseChannel: ServerChildChannel>: ServerChildChannel {
    typealias Value = BaseChannel.Value

    private let sslContext: NIOSSLContext
    private let baseChannel: BaseChannel
    private let logger: Logger

    /// - Parameters:
    ///   - baseChannel: The underlying channel (e.g., `HTTP1WebSocketUpgradeChannel`).
    ///   - tlsConfiguration: TLS configuration. Works correctly even when it includes `sslContextCallback`.
    ///   - logger: Logger destination.
    init(_ baseChannel: BaseChannel, tlsConfiguration: TLSConfiguration, logger: Logger) throws {
        self.sslContext = try NIOSSLContext(configuration: tlsConfiguration)
        self.baseChannel = baseChannel
        self.logger = logger
    }

    /// Inserts the TLS handler and the peer cert capture handler into the child channel's pipeline in order.
    @inlinable
    func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
        let captureLogger = self.logger
        let sslContext = self.sslContext
        return channel.eventLoop.makeCompletedFuture {
            // 1. TLS handler: optionalVerification + trustRoots are already included in sslContext.
            //    Safely passes connections without a cert (no preconditionFailure).
            try channel.pipeline.syncOperations.addHandler(
                NIOSSLServerHandler(context: sslContext)
            )
            // 2. PeerCertCaptureHandler: at handlerAdded time, TLS handshake is complete and
            //    nioSSL_peerCertificate() returns the cert (if present).
            //    Stored in globalPeerCertStore keyed by remoteAddress.
            //    Connections without a cert store nil and are treated as "no cert".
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
