import Foundation
import Testing

@testable import KubeletServer

// MARK: - CSRManagerTests
//
// `CSRManager.buildCSRBody(csrName:csrPEM:signerName:expirationSeconds:usages:)` の
// JSON body 構造を検証する。
//
// openssl Process を使った CSR 生成(generateCSR)と実際の提出(submitCSR)は
// e2e-m10 T3 で実機カバー済みのため、ここでは body 構築の正しさに絞る。

@Suite("CSRManager body builder")
struct CSRManagerTests {

    // MARK: - Helpers

    /// buildCSRBody を呼び出して JSON を辞書にデシリアライズして返す。
    private func decodedBody(
        csrName: String = "test-csr",
        csrPEM: String = "FAKE-CSR-PEM",
        signerName: String = "kubernetes.io/kubelet-serving",
        expirationSeconds: Int = 86400,
        usages: [String] = ["digital signature", "server auth"]
    ) throws -> [String: Any] {
        let data = try CSRManager.buildCSRBody(
            csrName: csrName,
            csrPEM: csrPEM,
            signerName: signerName,
            expirationSeconds: expirationSeconds,
            usages: usages
        )
        let json = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        return json
    }

    // MARK: - Tests

    /// apiVersion が `certificates.k8s.io/v1` であること。
    @Test("apiVersion is certificates.k8s.io/v1")
    func apiVersion() throws {
        let json = try decodedBody()
        let apiVersion = try #require(json["apiVersion"] as? String)
        #expect(apiVersion == "certificates.k8s.io/v1")
    }

    /// kind が `CertificateSigningRequest` であること。
    @Test("kind is CertificateSigningRequest")
    func kind() throws {
        let json = try decodedBody()
        let kind = try #require(json["kind"] as? String)
        #expect(kind == "CertificateSigningRequest")
    }

    /// metadata.name が指定した csrName であること。
    @Test("metadata.name equals csrName")
    func metadataName() throws {
        let name = "kanata-mynode-1234567890"
        let json = try decodedBody(csrName: name)
        let metadata = try #require(json["metadata"] as? [String: Any])
        let got = try #require(metadata["name"] as? String)
        #expect(got == name)
    }

    /// spec.signerName が `kubernetes.io/kubelet-serving` であること。
    @Test("spec.signerName is kubernetes.io/kubelet-serving")
    func specSignerName() throws {
        let json = try decodedBody()
        let spec = try #require(json["spec"] as? [String: Any])
        let signer = try #require(spec["signerName"] as? String)
        #expect(signer == "kubernetes.io/kubelet-serving")
    }

    /// spec.usages が ["digital signature", "server auth"] であること。
    @Test("spec.usages contains required usages")
    func specUsages() throws {
        let json = try decodedBody()
        let spec = try #require(json["spec"] as? [String: Any])
        let usages = try #require(spec["usages"] as? [String])
        #expect(usages.contains("digital signature"))
        #expect(usages.contains("server auth"))
        #expect(usages.count == 2)
    }

    /// spec.expirationSeconds が渡した値と一致すること。
    @Test("spec.expirationSeconds matches argument")
    func specExpirationSeconds() throws {
        let exp = 3600
        let json = try decodedBody(expirationSeconds: exp)
        let spec = try #require(json["spec"] as? [String: Any])
        let got = try #require(spec["expirationSeconds"] as? Int)
        #expect(got == exp)
    }

    /// spec.request が csrPEM を base64 エンコードした値であること。
    @Test("spec.request is base64-encoded csrPEM")
    func specRequestIsBase64OfCsrPEM() throws {
        let pem = "-----BEGIN CERTIFICATE REQUEST-----\nFAKEDATA\n-----END CERTIFICATE REQUEST-----\n"
        let json = try decodedBody(csrPEM: pem)
        let spec = try #require(json["spec"] as? [String: Any])
        let requestBase64 = try #require(spec["request"] as? String)

        // デコードして元の PEM と一致すること
        let decoded = try #require(Data(base64Encoded: requestBase64))
        let decodedStr = try #require(String(data: decoded, encoding: .utf8))
        #expect(decodedStr == pem)
    }

    /// 異なる csrPEM を渡すと spec.request も異なること。
    @Test("spec.request differs for different csrPEM")
    func specRequestDiffersForDifferentPEM() throws {
        let pem1 = "PEM-DATA-1"
        let pem2 = "PEM-DATA-2"
        let json1 = try decodedBody(csrPEM: pem1)
        let json2 = try decodedBody(csrPEM: pem2)
        let spec1 = try #require(json1["spec"] as? [String: Any])
        let spec2 = try #require(json2["spec"] as? [String: Any])
        let req1 = try #require(spec1["request"] as? String)
        let req2 = try #require(spec2["request"] as? String)
        #expect(req1 != req2)
    }

    /// カスタム usages を渡したとき spec.usages に反映されること。
    @Test("custom usages are preserved")
    func customUsages() throws {
        let customUsages = ["digital signature", "server auth", "key encipherment"]
        let json = try decodedBody(usages: customUsages)
        let spec = try #require(json["spec"] as? [String: Any])
        let got = try #require(spec["usages"] as? [String])
        #expect(Set(got) == Set(customUsages))
    }

    /// 結果の Data が有効な JSON でデシリアライズ可能なこと。
    @Test("output is valid JSON")
    func outputIsValidJSON() throws {
        let data = try CSRManager.buildCSRBody(
            csrName: "test",
            csrPEM: "PEM",
            signerName: "kubernetes.io/kubelet-serving",
            expirationSeconds: 86400,
            usages: ["digital signature", "server auth"]
        )
        #expect(!data.isEmpty)
        // デシリアライズ可能かつ必須フィールドが揃っていること
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["apiVersion"] != nil)
        #expect(json["kind"] != nil)
        #expect(json["metadata"] != nil)
        #expect(json["spec"] != nil)
    }
}
