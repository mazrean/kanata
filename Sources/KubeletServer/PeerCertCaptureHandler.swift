import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOSSL
import NIOTLS

// MARK: - PeerCertStore
//
// M11 mTLS: Captures the peer cert when the TLS handshake completes on the EventLoop,
// and stores it per connection. RequestContext.init(source:) runs off the EventLoop,
// so syncOperations cannot be used there (assertInEventLoop would cause a precondition failure).
//
// M12 WS cross-phase fix: changed the store key from ObjectIdentifier(channel) to
// channel.remoteAddress (as a string).
//
// Reason: Hummingbird's http1WebSocketUpgrade creates separate NIOAsyncChannel wrappers
// for the HTTP phase and the WS phase, so their ObjectIdentifiers differ.
// HTTP phase (08c0) captures cert → WS phase (0a80) looks up → keyNotFound.
// However, HTTP/1.1 WS upgrade is an in-place upgrade on the same TCP connection,
// so remoteAddress (srcIP:srcPort) is the same for both HTTP and WS phases.
// → Using remoteAddress as the key allows the same entry to be referenced across the HTTP/WS upgrade.
//
// RequestContext.init only reads from the dictionary synchronously under a mutex lock (no EventLoop operations).
//
// M12 capture timing fix:
// PeerCertCaptureHandler is added to the pipeline by PeerCertCaptureTLSChannel immediately after
// the TLS handler (before the handshake). Therefore handlerAdded/channelActive fire before
// handshake completion, making nioSSL_peerCertificate() return nil.
// The handshakeCompleted event is consumed by Hummingbird's NIOAsyncChannel and never reaches here.
// → Use channelRead as the primary capture path.
//   Application data only flows after the TLS handshake completes, so nioSSL_peerCertificate()
//   is guaranteed to return the cert (if present) at the first channelRead.
//   This ensures capture happens before the lookup in KubeletRequestContext.init(source:).

/// Global store that manages per-connection peer certs.
///
/// The key is the string representation of `channel.remoteAddress` (e.g., `"[::1]:49012"` or `"192.168.1.1:49012"`).
/// Different channel wrappers are used for the HTTP phase and the WS phase, but the same TCP connection
/// has a matching remoteAddress, allowing the same entry to be referenced across the WS upgrade.
///
/// - Note: `NIOLockedValueBox` is protected by a mutex, so reads and writes are safe from outside the EventLoop.
///   Connections without a cert store `nil` explicitly as the `NIOSSLCertificate?` value,
///   distinguishing "handshake not yet complete" from "handshake complete but no cert".
let globalPeerCertStore = NIOLockedValueBox<[String: NIOSSLCertificate?]>([:])

// MARK: - PeerCertCaptureHandler

/// ChannelHandler that writes the TLS peer cert into `globalPeerCertStore`.
///
/// Added to the pipeline by `PeerCertCaptureTLSChannel` immediately after the TLS handler.
///
/// ## Capture timing
/// - **channelRead**: Primary path. Application data only flows after TLS handshake completion,
///   so `nioSSL_peerCertificate()` returns the cert (if present) at the first `channelRead`.
///   Once captured, subsequent `channelRead` calls skip re-capture.
///   No cert (optional connection) stores nil, treated as "no cert".
/// - **handshakeCompleted**: Fallback. For future cases where Hummingbird forwards TLSUserEvent.
/// - **handlerAdded / channelActive**: Attempts capture but normally returns nil since TLS handshake is not yet complete.
///   May result in early storage as "no cert" connection, but channelRead will overwrite it.
///
/// - Important: All methods are called on the EventLoop, satisfying `syncOperations` constraints.
final class PeerCertCaptureHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny

    private let logger: Logger
    // Flag to avoid duplicate capture in channelRead. Set to true once the cert is captured.
    // Only accessed on the EventLoop, so no locking is needed.
    private var certCaptured = false

    init(logger: Logger = Logger(label: "kanata.mtls")) {
        self.logger = logger
    }

    // MARK: - cert capture helpers

    /// Returns the remoteAddress as a string key. Falls back to ObjectIdentifier if remoteAddress is nil.
    private func storeKey(for channel: Channel) -> String {
        if let addr = channel.remoteAddress {
            return "\(addr)"
        }
        return "oid:\(ObjectIdentifier(channel))"
    }

    /// Common logic to retrieve the cert and store it. Must be called on the EventLoop.
    /// - Returns: true if a cert was retrieved (nil cert is stored as "no cert" and returns false).
    @discardableResult
    private func captureCert(context: ChannelHandlerContext, trigger: String) -> Bool {
        let cert = try? context.channel.pipeline.syncOperations.nioSSL_peerCertificate()
        let key = storeKey(for: context.channel)
        globalPeerCertStore.withLockedValue { $0[key] = .some(cert) }
        logger.info(
            "PeerCertCaptureHandler: cert captured",
            metadata: [
                "trigger": .string(trigger),
                "remoteAddr": .string(key),
                "certPresent": .string(cert != nil ? "true" : "false"),
                "certCN": .string(cert?.subjectCN ?? "(nil)"),
            ]
        )
        return cert != nil
    }

    // MARK: - ChannelInboundHandler

    /// Fallback: attempts capture for early pipeline entry cases. Normally nil since handshake is not yet complete.
    func handlerAdded(context: ChannelHandlerContext) {
        captureCert(context: context, trigger: "handlerAdded")
    }

    /// Fallback: also attempts capture when the channel becomes active.
    func channelActive(context: ChannelHandlerContext) {
        captureCert(context: context, trigger: "channelActive")
        context.fireChannelActive()
    }

    /// Fallback: for cases where handshakeCompleted event is received (e.g., future Hummingbird changes).
    func userInboundEventReceived(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            if captureCert(context: context, trigger: "handshakeCompleted") {
                certCaptured = true
            }
        }
        context.fireUserInboundEventTriggered(event)
    }

    /// Primary path: application data only flows after TLS handshake completion.
    /// The cert is guaranteed to be available (if present) at the first channelRead.
    /// Once captured, subsequent calls are skipped; fireChannelRead is always called.
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if !certCaptured {
            if captureCert(context: context, trigger: "channelRead") {
                certCaptured = true
            }
        }
        context.fireChannelRead(data)
    }

    /// Removes the entry from the store when the channel closes, preventing memory leaks.
    func channelInactive(context: ChannelHandlerContext) {
        let key = storeKey(for: context.channel)
        _ = globalPeerCertStore.withLockedValue { $0.removeValue(forKey: key) }
        context.fireChannelInactive()
    }
}
