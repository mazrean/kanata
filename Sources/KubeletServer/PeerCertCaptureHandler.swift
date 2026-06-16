import Logging
import NIOCore
import NIOConcurrencyHelpers
import NIOSSL
import NIOTLS

// MARK: - PeerCertStore
//
// M11 mTLS: TLS handshake が EventLoop 上で完了したタイミングで peer cert を取得し、
// 接続ごとに保存する。RequestContext.init(source:) は EventLoop 外なので
// syncOperations を使えない(assertInEventLoop で precondition 違反)。
//
// M12 WS またぎ修正: store のキーを ObjectIdentifier(channel) から
// channel.remoteAddress(文字列)に変更。
//
// 理由: Hummingbird の http1WebSocketUpgrade は HTTP phase と WS phase で別の
// NIOAsyncChannel ラッパーを生成するため ObjectIdentifier が異なる。
// HTTP phase(08c0)に capture → WS phase(0a80)で lookup → keyNotFound。
// しかし HTTP/1.1 WS upgrade は同一 TCP 接続上の in-place upgrade なので
// remoteAddress(srcIP:srcPort)は HTTP/WS 両 phase で一致する。
// → remoteAddress をキーにすることで HTTP/WS をまたいで同じエントリを参照できる。
//
// RequestContext.init では mutex ロックで同期的に読むだけ(EventLoop 操作なし)。
//
// M12 capture タイミング修正:
// PeerCertCaptureHandler は PeerCertCaptureTLSChannel によって TLS handler の
// 直後(handshake より前)に pipeline へ追加される。
// そのため handlerAdded/channelActive は handshake 完了前に発火し、
// nioSSL_peerCertificate() = nil になる。
// handshakeCompleted イベントは Hummingbird の NIOAsyncChannel が消費するため届かない。
// → channelRead を主要 capture パスとする。
//   アプリデータは TLS handshake 完了後にしか流れないため、
//   最初の channelRead 時点で nioSSL_peerCertificate() は必ず cert を返す(ある場合)。
//   KubeletRequestContext.init(source:) での lookup より前に capture できる。

/// 接続ごとの peer cert を管理するグローバルストア。
///
/// キーは `channel.remoteAddress` の文字列表現(例: `"[::1]:49012"`や`"192.168.1.1:49012"`)。
/// HTTP phase と WS phase で異なる channel ラッパーが使われるが同一 TCP 接続は
/// remoteAddress が一致するため、WS upgrade をまたいで同じエントリを参照できる。
///
/// - Note: `NIOLockedValueBox` は mutex で保護されているので EventLoop 外からも安全に読み書きできる。
///   `NIOSSLCertificate?` の値で cert がない接続は `nil` を明示的に格納し、
///   「handshake 未完了」と「handshake 完了だが cert なし」を区別する。
let globalPeerCertStore = NIOLockedValueBox<[String: NIOSSLCertificate?]>([:])

// MARK: - PeerCertCaptureHandler

/// TLS peer cert を `globalPeerCertStore` に書き込む ChannelHandler。
///
/// `PeerCertCaptureTLSChannel` によって TLS handler の直後に pipeline へ追加される。
///
/// ## capture タイミング
/// - **channelRead**: 主要パス。アプリデータは TLS handshake 完了後にしか流れないため、
///   最初の `channelRead` 時点で `nioSSL_peerCertificate()` が cert を返す(ある場合)。
///   cert を取得できたら以後の `channelRead` では再取得しない。
///   cert なし(optional 接続)は nil を格納し「cert なし」として扱う。
/// - **handshakeCompleted**: 保険。将来 Hummingbird が TLSUserEvent を転送するケース。
/// - **handlerAdded / channelActive**: cert を試みるが TLS handshake 前のため通常は nil。
///   「cert なし接続」としての早期格納になる場合があるが、channelRead が上書きする。
///
/// - Important: すべてのメソッドは EventLoop 上で呼ばれるため `syncOperations` の制約を満たす。
final class PeerCertCaptureHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny

    private let logger: Logger
    // channelRead での重複 capture を避けるフラグ。cert が取れたら true にする。
    // EventLoop 上でのみアクセスするため排他制御不要。
    private var certCaptured = false

    init(logger: Logger = Logger(label: "kanata.mtls")) {
        self.logger = logger
    }

    // MARK: - cert capture helpers

    /// remoteAddress を文字列キーとして返す。nil なら fallback として ObjectIdentifier を使う。
    private func storeKey(for channel: Channel) -> String {
        if let addr = channel.remoteAddress {
            return "\(addr)"
        }
        return "oid:\(ObjectIdentifier(channel))"
    }

    /// cert を取得して store に格納する共通処理。EventLoop 上から呼ぶこと。
    /// - Returns: cert が取得できた場合 true(nil cert は「cert なし」として格納し false を返す)。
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

    /// 保険: 早期に pipeline に入ったケースで試みる。通常 handshake 前なので nil になる。
    func handlerAdded(context: ChannelHandlerContext) {
        captureCert(context: context, trigger: "handlerAdded")
    }

    /// 保険: channel がアクティブになった時点でも試みる。
    func channelActive(context: ChannelHandlerContext) {
        captureCert(context: context, trigger: "channelActive")
        context.fireChannelActive()
    }

    /// 保険: handshakeCompleted イベントを受け取れる場合(将来の Hummingbird 変更等)。
    func userInboundEventReceived(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            if captureCert(context: context, trigger: "handshakeCompleted") {
                certCaptured = true
            }
        }
        context.fireUserInboundEventTriggered(event)
    }

    /// 主要パス: アプリデータは TLS handshake 完了後にしか流れない。
    /// 初回 channelRead 時点で cert は確実に取得できる(ある場合)。
    /// cert を取得できたら以降はスキップし、必ず fireChannelRead を呼ぶ。
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if !certCaptured {
            if captureCert(context: context, trigger: "channelRead") {
                certCaptured = true
            }
        }
        context.fireChannelRead(data)
    }

    /// channel 終了時に store からエントリを削除してメモリリークを防ぐ。
    func channelInactive(context: ChannelHandlerContext) {
        let key = storeKey(for: context.channel)
        globalPeerCertStore.withLockedValue { $0.removeValue(forKey: key) }
        context.fireChannelInactive()
    }
}
