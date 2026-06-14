import Foundation
import NIOConcurrencyHelpers
import NIOSSL

// MARK: - ServingCertHolder

/// TLS serving cert/key のホルダー。
///
/// `sslContextCallback` は `@Sendable` 同期クロージャ(await 不可)のため actor は使えない。
/// `NIOLockedValueBox` でスレッドセーフな mutation を保証する。
///
/// `update(cert:key:)` で新しい cert/key に差し替え、
/// `sslContextCallback` が TLS handshake ごとに最新の値を NIO へ返す。
/// KubeletServer の再起動なしに CSR ローテが可能。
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

    /// 現在保持している証明書と秘密鍵を返す。
    ///
    /// KubeletServer.start() で TLSConfiguration の初期値を構築するために使用する。
    public func currentCertAndKey() -> (NIOSSLCertificate, NIOSSLPrivateKey) {
        box.withLockedValue { state in (state.cert, state.key) }
    }

    /// 保持している証明書と秘密鍵を新しいものに差し替える。
    ///
    /// 呼び出し後の TLS handshake から新しい cert が使われる。
    /// CSRManager が renewal 成功時にのみ呼び出すこと(失敗時は旧 cert を維持)。
    public func update(cert: NIOSSLCertificate, key: NIOSSLPrivateKey) {
        box.withLockedValue { state in
            state.cert = cert
            state.key = key
        }
    }

    /// `TLSConfiguration.sslContextCallback` に設定するクロージャ。
    ///
    /// TLS handshake ごとに呼ばれ、その時点で保持している cert/key を NIO へ供給する。
    /// `@Sendable` 同期クロージャとして渡せる。
    public var sslContextCallback: NIOSSLContextCallback {
        // クロージャ内でキャプチャするのは box のみ(Sendable)。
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
