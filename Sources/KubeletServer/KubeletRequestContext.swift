import Foundation
import Hummingbird
import HummingbirdWebSocket
import Logging
import NIOCore
import NIOSSL

// MARK: - KubeletRequestContext
//
// M11 mTLS: apiserver は client cert(CN=kube-apiserver-kubelet-client, O=system:masters 相当)で
// 接続して token を渡さない。peer cert を RequestContext に保持し、
// CN/O を user/groups として TokenReview の代わりに SAR に渡す。
//
// peer cert 取得の制約:
//   `pipeline.syncOperations` は assertInEventLoop() を持つため、
//   RequestContext.init(source:) から呼ぶと precondition 違反でクラッシュする。
//   (TLSChannel.swift の setup は EventLoop 上だが、RequestContext.init は
//    Hummingbird のリクエスト処理コンテキストから呼ばれ EventLoop 外になりうる)
//
// 解決策: PeerCertCaptureHandler が handlerAdded / handshakeCompleted のタイミングで
//   EventLoop 上で cert を取得し、globalPeerCertStore に書き込む。
//   RequestContext.init ではその辞書を mutex ロックで同期的に読むだけ(EventLoop 操作なし)。
//
// M12 WS またぎ:
//   store のキーは channel.remoteAddress(文字列)。HTTP phase と WS phase は
//   Hummingbird が別 channel ラッパーを生成するが同一 TCP 接続(in-place upgrade)なので
//   remoteAddress が一致する。objectIdentifier ベースの前の実装は WS で miss していた。

/// peer cert を保持する Kubelet 専用 RequestContext。
///
/// `BasicWebSocketRequestContext` と同型で `peerCertificate` フィールドを追加。
public struct KubeletRequestContext: RequestContext, WebSocketRequestContext {
    public var coreContext: CoreRequestContextStorage
    public let webSocket: WebSocketHandlerReference<Self>

    /// TLS handshake で提示された peer 証明書(client cert)。
    /// optionalVerification モードなので nil も正常(client cert を送らないケース)。
    /// PeerCertCaptureHandler が handshake 完了時に globalPeerCertStore に書き込んだ値を参照する。
    public let peerCertificate: NIOSSLCertificate?

    // M12 instrumentation: 断絶点特定のための静的 logger。
    // KubeletRequestContext は struct で logger フィールドを持てないため static で定義。
    private static let instrLogger = Logger(label: "kanata.mtls.ctx")

    public init(source: ApplicationRequestContextSource) {
        self.coreContext = .init(source: source)
        self.webSocket = .init()
        // globalPeerCertStore から mutex ロックで同期取得。
        // EventLoop 操作なし — syncOperations は使わない。
        //
        // キーは remoteAddress の文字列表現。HTTP phase と WS phase は別 channel ラッパーだが
        // 同一 TCP 接続(in-place upgrade)なので remoteAddress が一致し、同じエントリを参照できる。
        // remoteAddress が取れない場合(テスト等)は ObjectIdentifier を文字列化してフォールバック。
        let remoteAddr = source.channel.remoteAddress.map { "\($0)" }
            ?? "oid:\(ObjectIdentifier(source.channel))"
        let result = globalPeerCertStore.withLockedValue { store -> NIOSSLCertificate?? in
            // store[key] は Optional<Optional<NIOSSLCertificate>>:
            //   .none        → キーなし(未登録: non-TLS or handshake 未完了)
            //   .some(.none) → handshake 完了したが client cert なし
            //   .some(.some) → handshake 完了、cert あり
            store[remoteAddr]
        }
        // M12 instrumentation: remoteAddr・store の状態を記録。
        // PeerCertCaptureHandler の remoteAddr と比較して HTTP/WS 両 phase でキーが一致するか確認。
        let storeState: String
        switch result {
        case .none:
            storeState = "keyNotFound"
        case .some(.none):
            storeState = "certNil"
        case .some(.some(let c)):
            storeState = "certPresent(CN=\(c.subjectCN ?? "(nil)"))"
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
    /// Subject の CN(commonName)を返す。複数ある場合は最後のもの。
    var subjectCN: String? {
        subjectName
            .filter { $0.type == .commonName }
            .last?
            .value
    }

    /// Subject の O(organization)一覧を返す。Kubernetes の groups に対応。
    var subjectOrganizations: [String] {
        subjectName
            .filter { $0.type == .organization }
            .map { $0.value }
    }
}
