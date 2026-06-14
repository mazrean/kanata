import Foundation
import NIOSSL
import Testing

@testable import KubeletServer

// MARK: - ServingCertHolderTests
//
// `ServingCertHolder` の不変条件:
//   1. currentCertAndKey() が保持する cert/key を返す。
//   2. update(cert:key:) 後に currentCertAndKey() が新しい cert/key を返す。
//   3. update() を複数回呼んだとき、最後の cert/key が返る。
//
// sslContextCallback のコールパス( NIO の EventLoopPromise が必要)は
// `box` の同じ参照を経由するため、currentCertAndKey() の正しさで
// callback の正しさも保証される。
// NIO の EmbeddedEventLoop をテスト依存に追加せず回帰コストを最小化する。

@Suite("ServingCertHolder")
struct ServingCertHolderTests {

    // MARK: - Helpers

    /// テスト用の自己署名 cert/key を生成する。
    ///
    /// 異なる IP を指定して別の証明書を生成できる。
    private func makeCert(ip: String = "127.0.0.1") throws -> (NIOSSLCertificate, NIOSSLPrivateKey) {
        try generateSelfSignedCert(ip: ip)
    }

    // MARK: - Tests

    /// currentCertAndKey() が初期 cert/key を DER レベルで返すこと。
    @Test("currentCertAndKey returns initial cert by DER")
    func currentCertAndKeyReturnsInitialCert() throws {
        let (cert, key) = try makeCert(ip: "192.0.2.1")
        let holder = ServingCertHolder(cert: cert, key: key)

        let (got, _) = holder.currentCertAndKey()
        let derExpected = try cert.toDERBytes()
        let derGot     = try got.toDERBytes()
        #expect(derExpected == derGot)
    }

    /// update(cert:key:) 後に currentCertAndKey() が新しい cert を返すこと。
    @Test("currentCertAndKey reflects update()")
    func currentCertAndKeyReflectsUpdate() throws {
        let (cert1, key1) = try makeCert(ip: "192.0.2.1")
        let (cert2, key2) = try makeCert(ip: "192.0.2.2")
        let holder = ServingCertHolder(cert: cert1, key: key1)

        holder.update(cert: cert2, key: key2)

        let (got, _) = holder.currentCertAndKey()
        let der2   = try cert2.toDERBytes()
        let derGot = try got.toDERBytes()
        #expect(der2 == derGot, "update() 後に cert2 が返るべき")
    }

    /// update() 前後で cert が異なること(DER で差異確認)。
    @Test("cert changes after update()")
    func certChangesAfterUpdate() throws {
        let (cert1, key1) = try makeCert(ip: "192.0.2.1")
        let (cert2, key2) = try makeCert(ip: "192.0.2.2")
        let holder = ServingCertHolder(cert: cert1, key: key1)

        let (before, _) = holder.currentCertAndKey()
        holder.update(cert: cert2, key: key2)
        let (after, _) = holder.currentCertAndKey()

        let derBefore = try before.toDERBytes()
        let derAfter  = try after.toDERBytes()
        #expect(derBefore != derAfter, "update() 前後で cert DER が異なるべき")
    }

    /// update() を複数回呼んだとき、最後の cert が返ること。
    @Test("currentCertAndKey returns last cert after multiple updates")
    func currentCertAndKeyReturnsLastCert() throws {
        let (cert1, key1) = try makeCert(ip: "192.0.2.1")
        let (cert2, key2) = try makeCert(ip: "192.0.2.2")
        let (cert3, key3) = try makeCert(ip: "192.0.2.3")
        let holder = ServingCertHolder(cert: cert1, key: key1)

        holder.update(cert: cert2, key: key2)
        holder.update(cert: cert3, key: key3)

        let (got, _) = holder.currentCertAndKey()
        let der3   = try cert3.toDERBytes()
        let derGot = try got.toDERBytes()
        #expect(der3 == derGot, "最後に update した cert3 が返るべき")
    }
}
