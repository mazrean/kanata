import Foundation
import NIOSSL
import Testing

@testable import KubeletServer

// MARK: - ServingCertHolderTests
//
// Invariants of `ServingCertHolder`:
//   1. currentCertAndKey() returns the held cert/key.
//   2. After update(cert:key:), currentCertAndKey() returns the new cert/key.
//   3. After multiple update() calls, the last cert/key is returned.
//
// The sslContextCallback call path (which requires NIO EventLoopPromise) goes
// through the same `box` reference, so correctness of currentCertAndKey()
// also guarantees correctness of the callback.
// NIO EmbeddedEventLoop is not added as a test dependency to minimize regression cost.

@Suite("ServingCertHolder")
struct ServingCertHolderTests {

    // MARK: - Helpers

    /// Generates a self-signed cert/key for testing.
    ///
    /// A different certificate can be produced by specifying a different IP.
    private func makeCert(ip: String = "127.0.0.1") throws -> (NIOSSLCertificate, NIOSSLPrivateKey) {
        try generateSelfSignedCert(ip: ip)
    }

    // MARK: - Tests

    /// Verify that currentCertAndKey() returns the initial cert/key at the DER level.
    @Test("currentCertAndKey returns initial cert by DER")
    func currentCertAndKeyReturnsInitialCert() throws {
        let (cert, key) = try makeCert(ip: "192.0.2.1")
        let holder = ServingCertHolder(cert: cert, key: key)

        let (got, _) = holder.currentCertAndKey()
        let derExpected = try cert.toDERBytes()
        let derGot     = try got.toDERBytes()
        #expect(derExpected == derGot)
    }

    /// Verify that currentCertAndKey() returns the new cert after update(cert:key:).
    @Test("currentCertAndKey reflects update()")
    func currentCertAndKeyReflectsUpdate() throws {
        let (cert1, key1) = try makeCert(ip: "192.0.2.1")
        let (cert2, key2) = try makeCert(ip: "192.0.2.2")
        let holder = ServingCertHolder(cert: cert1, key: key1)

        holder.update(cert: cert2, key: key2)

        let (got, _) = holder.currentCertAndKey()
        let der2   = try cert2.toDERBytes()
        let derGot = try got.toDERBytes()
        #expect(der2 == derGot, "cert2 should be returned after update()")
    }

    /// Verify that the cert differs before and after update() (confirmed at the DER level).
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
        #expect(derBefore != derAfter, "cert DER should differ before and after update()")
    }

    /// Verify that the last cert is returned after multiple update() calls.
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
        #expect(der3 == derGot, "cert3 — the last one updated — should be returned")
    }
}
