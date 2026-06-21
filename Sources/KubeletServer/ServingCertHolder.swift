import Foundation
import NIOConcurrencyHelpers
import NIOSSL

// MARK: - ServingCertHolder

/// Holder for TLS serving cert/key.
///
/// `sslContextCallback` is a `@Sendable` synchronous closure (no await), so an actor cannot be used.
/// `NIOLockedValueBox` ensures thread-safe mutation.
///
/// Call `update(cert:key:)` to swap in a new cert/key.
/// `sslContextCallback` returns the latest value to NIO on each TLS handshake.
/// Enables CSR rotation without restarting KubeletServer.
public final class ServingCertHolder: Sendable {

    // MARK: - Internal State

    private struct State {
        var cert: NIOSSLCertificate
        var key: NIOSSLPrivateKey
    }

    private let box: NIOLockedValueBox<State>

    // MARK: - Init

    public init(cert: NIOSSLCertificate, key: NIOSSLPrivateKey) {
        self.box = NIOLockedValueBox(State(cert: cert, key: key))
    }

    // MARK: - Public API

    /// Returns the currently held certificate and private key.
    ///
    /// Used to build the initial TLSConfiguration value in KubeletServer.start().
    public func currentCertAndKey() -> (NIOSSLCertificate, NIOSSLPrivateKey) {
        box.withLockedValue { state in (state.cert, state.key) }
    }

    /// Replaces the held certificate and private key with new ones.
    ///
    /// New TLS handshakes after this call will use the new cert.
    /// Should only be called by CSRManager on successful renewal (retain the old cert on failure).
    public func update(cert: NIOSSLCertificate, key: NIOSSLPrivateKey) {
        box.withLockedValue { state in
            state.cert = cert
            state.key = key
        }
    }

    /// Closure to set on `TLSConfiguration.sslContextCallback`.
    ///
    /// Called on each TLS handshake to supply the currently held cert/key to NIO.
    /// Can be passed as a `@Sendable` synchronous closure.
    public var sslContextCallback: NIOSSLContextCallback {
        // Only box is captured inside the closure (Sendable).
        let box = self.box
        return { _, promise in
            let (cert, key) = box.withLockedValue { state in
                (state.cert, state.key)
            }
            var override = NIOSSLContextConfigurationOverride()
            override.certificateChain = [.certificate(cert)]
            override.privateKey = .privateKey(key)
            promise.succeed(override)
        }
    }
}
