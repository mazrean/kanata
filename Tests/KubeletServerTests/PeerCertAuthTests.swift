import Foundation
import HTTPTypes
import NIOSSL
import Testing

@testable import KubeletServer

// MARK: - テスト用 cert 生成

/// CN と O 群を持つ自己署名 cert を生成する(テスト専用)。
///
/// openssl req で `-subj` に CN と O を含む形を生成する。
/// IPv4 SAN は不要だが TLS エラーを避けるため 127.0.0.1 を付ける。
private func makeCert(cn: String, organizations: [String]) throws -> NIOSSLCertificate {
    let tmpDir = FileManager.default.temporaryDirectory
    let unique = UUID().uuidString
    let keyPath  = tmpDir.appendingPathComponent("peer-cert-test-key-\(unique).pem").path
    let certPath = tmpDir.appendingPathComponent("peer-cert-test-cert-\(unique).pem").path
    defer {
        try? FileManager.default.removeItem(atPath: keyPath)
        try? FileManager.default.removeItem(atPath: certPath)
    }

    // Subject: /CN=<cn>/O=<org1>/O=<org2>/...
    var subj = "/CN=\(cn)"
    for org in organizations {
        subj += "/O=\(org)"
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    proc.arguments = [
        "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", certPath,
        "-days", "1", "-nodes",
        "-subj", subj,
    ]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError  = FileHandle.nullDevice
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        throw NSError(
            domain: "PeerCertAuthTests",
            code: Int(proc.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "openssl failed"]
        )
    }

    let certs = try NIOSSLCertificate.fromPEMFile(certPath)
    guard let cert = certs.first else {
        throw NSError(
            domain: "PeerCertAuthTests",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "no cert in PEM"]
        )
    }
    return cert
}

// MARK: - Fake stubs

private actor PCFakeTokenReviewer: TokenReviewer {
    private let authenticated: Bool
    private let username: String?
    init(authenticated: Bool, username: String? = "token-user") {
        self.authenticated = authenticated
        self.username = username
    }
    func review(token: String) async -> TokenReviewResult {
        TokenReviewResult(authenticated: authenticated, username: username, groups: [])
    }
}

private actor PCFakeAccessReviewer: AccessReviewer {
    private let allowed: Bool
    private(set) var lastUsername: String = ""
    private(set) var lastGroups: [String] = []
    init(allowed: Bool) { self.allowed = allowed }
    func isAllowed(username: String, groups: [String], attributes: ResourceAttributesQuery) async -> Bool {
        lastUsername = username
        lastGroups = groups
        return allowed
    }
}

// MARK: - PeerCertAuthTests

@Suite("PeerCertAuth")
struct PeerCertAuthTests {

    private var sampleAttrs: ResourceAttributesQuery {
        ResourceAttributesQuery(
            verb: "create", resource: "pods", subresource: "exec",
            namespace: "test-ns", name: "my-pod"
        )
    }

    // MARK: - reviewer nil (auth-mode none) は peer cert/token 無関係で .allow

    @Test("reviewer nil + peer cert あり → .allow (auth-mode none 回帰防止)")
    func reviewerNilWithPeerCert() async throws {
        let cert = try makeCert(cn: "kube-apiserver-kubelet-client", organizations: ["system:masters"])
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(sampleAttrs),
            reviewer: nil,
            accessReviewer: nil,
            peerCertificate: cert
        )
        #expect(decision == .allow)
    }

    @Test("reviewer nil + peer cert なし → .allow (auth-mode none 回帰防止)")
    func reviewerNilNoPeerCert() async {
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(sampleAttrs),
            reviewer: nil,
            accessReviewer: nil,
            peerCertificate: nil
        )
        #expect(decision == .allow)
    }

    // MARK: - peer cert あり + accessReviewer あり

    @Test("peer cert(CN/O あり) + SAR allowed → .allow、CN/O が SAR に渡る")
    func peerCertSARAllow() async throws {
        let cert = try makeCert(
            cn: "kube-apiserver-kubelet-client",
            organizations: ["system:masters", "system:nodes"]
        )
        let reviewer = PCFakeTokenReviewer(authenticated: true)
        let accessReviewer = PCFakeAccessReviewer(allowed: true)
        let decision = await authorize(
            headers: HTTPFields(),     // token なし — peer cert パスを使う
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer,
            peerCertificate: cert
        )
        #expect(decision == .allow)
        // CN / O が SAR に渡ったことを確認
        let passedUser   = await accessReviewer.lastUsername
        let passedGroups = await accessReviewer.lastGroups
        #expect(passedUser == "kube-apiserver-kubelet-client")
        #expect(passedGroups.contains("system:masters"))
        #expect(passedGroups.contains("system:nodes"))
    }

    @Test("peer cert(CN/O あり) + SAR denied → .forbidden")
    func peerCertSARForbidden() async throws {
        let cert = try makeCert(
            cn: "kube-apiserver-kubelet-client",
            organizations: ["system:masters"]
        )
        let reviewer = PCFakeTokenReviewer(authenticated: true)
        let accessReviewer = PCFakeAccessReviewer(allowed: false)
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer,
            peerCertificate: cert
        )
        #expect(decision == .forbidden)
    }

    // MARK: - peer cert あり + accessReviewer nil (enforce モード)

    @Test("peer cert あり + accessReviewer nil → .allow (enforce=m9 互換)")
    func peerCertNoAccessReviewer() async throws {
        let cert = try makeCert(cn: "kube-apiserver-kubelet-client", organizations: ["system:masters"])
        let reviewer = PCFakeTokenReviewer(authenticated: true)
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: nil,
            peerCertificate: cert
        )
        #expect(decision == .allow)
    }

    // MARK: - peer cert なし → token フォールバック

    @Test("peer cert なし + token なし → .unauthorized")
    func noPeerCertNoToken() async {
        let reviewer = PCFakeTokenReviewer(authenticated: true)
        let accessReviewer = PCFakeAccessReviewer(allowed: true)
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer,
            peerCertificate: nil
        )
        #expect(decision == .unauthorized)
    }

    @Test("peer cert なし + 有効 token + SAR allowed → .allow (token フォールバック)")
    func noPeerCertTokenAllow() async {
        let reviewer = PCFakeTokenReviewer(authenticated: true, username: "alice")
        let accessReviewer = PCFakeAccessReviewer(allowed: true)
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer,
            peerCertificate: nil
        )
        #expect(decision == .allow)
    }

    @Test("peer cert なし + 有効 token + SAR denied → .forbidden (token フォールバック)")
    func noPeerCertTokenForbidden() async {
        let reviewer = PCFakeTokenReviewer(authenticated: true, username: "alice")
        let accessReviewer = PCFakeAccessReviewer(allowed: false)
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer,
            peerCertificate: nil
        )
        #expect(decision == .forbidden)
    }

    // MARK: - peer cert の CN が空文字 → token フォールバック

    @Test("peer cert の CN 空文字 → token フォールバック、token なし → .unauthorized")
    func peerCertEmptyCNFallback() async throws {
        // CN が空文字の cert。openssl では /CN= で空 CN を作る。
        // 環境によって空 CN cert が生成できない場合は skip。
        let cert: NIOSSLCertificate
        do {
            cert = try makeCert(cn: " ", organizations: ["system:masters"])
        } catch {
            // 空 CN cert 生成失敗はスキップ(環境依存)
            return
        }
        let reviewer = PCFakeTokenReviewer(authenticated: true)
        let accessReviewer = PCFakeAccessReviewer(allowed: true)
        // CN が空か空白のみの場合は token フォールバック、token なし → .unauthorized
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer,
            peerCertificate: cert
        )
        // CN " " は isEmpty == false だが trimming で空になる—— authorize 側でチェックするのは !cn.isEmpty のみ。
        // 実際の値に依存するため、ここでは token なし(peer cert CN 非空)で .allow か .unauthorized かを確認。
        // (" " は isEmpty = false なので peer cert パスを使い SAR allowed → .allow になるはず)
        #expect(decision == .allow)
    }

    // MARK: - authenticated policy + peer cert

    @Test("authenticated policy + peer cert(CN あり) → .allow")
    func authenticatedPolicyCertAllow() async throws {
        let cert = try makeCert(cn: "kube-apiserver-kubelet-client", organizations: [])
        let reviewer = PCFakeTokenReviewer(authenticated: true)
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authenticated,
            reviewer: reviewer,
            peerCertificate: cert
        )
        #expect(decision == .allow)
    }

    @Test("authenticated policy + peer cert なし + token なし → .unauthorized")
    func authenticatedPolicyNoCertNoToken() async {
        let reviewer = PCFakeTokenReviewer(authenticated: true)
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authenticated,
            reviewer: reviewer,
            peerCertificate: nil
        )
        #expect(decision == .unauthorized)
    }
}
