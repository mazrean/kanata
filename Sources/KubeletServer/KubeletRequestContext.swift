import Foundation
import Hummingbird
import HummingbirdWebSocket
import Logging
import NIOCore
import NIOSSL

// MARK: - KubeletRequestContext
//
// M11 mTLS: the apiserver connects with a client cert (CN=kube-apiserver-kubelet-client,
// O equivalent to system:masters) and does not pass a token. The peer cert is stored in
// RequestContext so that CN/O can be passed to the SAR as user/groups instead of a TokenReview.
//
// Constraint on obtaining peer cert:
//   `pipeline.syncOperations` has assertInEventLoop(), so calling it from
//   RequestContext.init(source:) would cause a precondition failure and crash.
//   (TLSChannel.swift setup runs on the EventLoop, but RequestContext.init is called
//    from Hummingbird's request processing context and may be off the EventLoop.)
//
// Solution: PeerCertCaptureHandler retrieves the cert on the EventLoop at handlerAdded /
//   handshakeCompleted time and writes it to globalPeerCertStore.
//   RequestContext.init only reads from that dictionary synchronously under a mutex lock (no EventLoop ops).
//
// M12 WS cross-phase:
//   The store key is channel.remoteAddress (as a string). HTTP and WS phases use different
//   Hummingbird channel wrappers, but it is an in-place upgrade on the same TCP connection,
//   so remoteAddress matches. The previous objectIdentifier-based implementation missed the WS phase.

/// Kubelet-specific RequestContext that holds the peer cert.
///
/// Same shape as `BasicWebSocketRequestContext` with an added `peerCertificate` field.
public struct KubeletRequestContext: RequestContext, WebSocketRequestContext {
    public var coreContext: CoreRequestContextStorage
    public let webSocket: WebSocketHandlerReference<Self>

    /// Peer certificate (client cert) presented during the TLS handshake.
    /// nil is normal in optionalVerification mode (client did not send a cert).
    /// References the value written to globalPeerCertStore by PeerCertCaptureHandler at handshake completion.
    public let peerCertificate: NIOSSLCertificate?

    // M12 instrumentation: static logger for identifying disconnect points.
    // KubeletRequestContext is a struct and cannot hold instance logger fields, so this is static.
    private static let instrLogger = Logger(label: "kanata.mtls.ctx")

    public init(source: ApplicationRequestContextSource) {
        self.coreContext = .init(source: source)
        self.webSocket = .init()
        // Synchronous read from globalPeerCertStore under a mutex lock.
        // No EventLoop operations — do not use syncOperations.
        //
        // The key is the string representation of remoteAddress. HTTP and WS phases use different
        // channel wrappers, but it is an in-place upgrade on the same TCP connection, so
        // remoteAddress matches and the same entry can be referenced.
        // Falls back to stringified ObjectIdentifier if remoteAddress is unavailable (e.g., in tests).
        let remoteAddr =
            source.channel.remoteAddress.map { "\($0)" }
            ?? "oid:\(ObjectIdentifier(source.channel))"
        let result = globalPeerCertStore.withLockedValue { store -> NIOSSLCertificate?? in
            // store[key] is Optional<Optional<NIOSSLCertificate>>:
            //   .none        → key not found (not registered: non-TLS or handshake not yet complete)
            //   .some(.none) → handshake complete but no client cert
            //   .some(.some) → handshake complete, cert present
            store[remoteAddr]
        }
        // M12 instrumentation: record remoteAddr and store state.
        // Compare with PeerCertCaptureHandler's remoteAddr to confirm the key matches in both HTTP and WS phases.
        let storeState: String
        switch result {
        case .none:
            storeState = "keyNotFound"
        case .some(.none):
            storeState = "certNil"
        case .some(.some(let cert)):
            storeState = "certPresent(CN=\(cert.subjectCN ?? "(nil)"))"
        }
        Self.instrLogger.info(
            "KubeletRequestContext: peerCertLookup",
            metadata: [
                "remoteAddr": .string(remoteAddr),
                "storeState": .string(storeState),
            ]
        )
        self.peerCertificate = result ?? nil
    }
}

// MARK: - NIOSSLCertificate helpers (M11 mTLS)

extension NIOSSLCertificate {
    /// Returns the Subject CN (commonName). If multiple are present, returns the last one.
    var subjectCN: String? {
        subjectName
            .filter { $0.type == .commonName }
            .last?
            .value
    }

    /// Returns the list of Subject O (organization) values. Corresponds to Kubernetes groups.
    var subjectOrganizations: [String] {
        subjectName
            .filter { $0.type == .organization }
            .map { $0.value }
    }
}
