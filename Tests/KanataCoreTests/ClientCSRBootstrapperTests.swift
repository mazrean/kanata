import Foundation
import Testing

@testable import KanataCore

// MARK: - ClientCSRBootstrapperTests

@Suite("ClientCSRBootstrapper")
struct ClientCSRBootstrapperTests {

    // MARK: - buildClientCSRBody

    @Test("buildClientCSRBody: signerName is kube-apiserver-client-kubelet")
    func csrBodySignerName() throws {
        let fakePEM = "-----BEGIN CERTIFICATE REQUEST-----\nZmFrZQ==\n-----END CERTIFICATE REQUEST-----\n"
        let data = try buildClientCSRBody(csrName: "test-node-csr", csrPEM: fakePEM)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let spec = json?["spec"] as? [String: Any]
        let signerName = spec?["signerName"] as? String
        #expect(signerName == "kubernetes.io/kube-apiserver-client-kubelet")
    }

    @Test("buildClientCSRBody: usages contains digital signature and client auth")
    func csrBodyUsages() throws {
        let fakePEM = "-----BEGIN CERTIFICATE REQUEST-----\nZmFrZQ==\n-----END CERTIFICATE REQUEST-----\n"
        let data = try buildClientCSRBody(csrName: "test-node-csr", csrPEM: fakePEM)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let spec = json?["spec"] as? [String: Any]
        let usages = spec?["usages"] as? [String] ?? []
        #expect(usages.contains("digital signature"))
        #expect(usages.contains("client auth"))
        // "server auth" must not be included (it belongs to serving CSRs)
        #expect(!usages.contains("server auth"))
    }

    @Test("buildClientCSRBody: metadata.name becomes the CSR name")
    func csrBodyName() throws {
        let fakePEM = "-----BEGIN CERTIFICATE REQUEST-----\nZmFrZQ==\n-----END CERTIFICATE REQUEST-----\n"
        let csrName = "kanata-node-testhost-1234567890"
        let data = try buildClientCSRBody(csrName: csrName, csrPEM: fakePEM)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let metadata = json?["metadata"] as? [String: Any]
        let name = metadata?["name"] as? String
        #expect(name == csrName)
    }

    @Test("buildClientCSRBody: request field is base64 of the CSR PEM")
    func csrBodyRequest() throws {
        let fakePEM = "-----BEGIN CERTIFICATE REQUEST-----\nZmFrZQ==\n-----END CERTIFICATE REQUEST-----\n"
        let data = try buildClientCSRBody(csrName: "test-csr", csrPEM: fakePEM)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let spec = json?["spec"] as? [String: Any]
        let requestBase64 = spec?["request"] as? String ?? ""
        // verify that base64-decoding gives back the original PEM
        let decoded = Data(base64Encoded: requestBase64).flatMap { String(data: $0, encoding: .utf8) }
        #expect(decoded == fakePEM)
    }

    @Test("buildClientCSRBody: kind and apiVersion are correct")
    func csrBodyKind() throws {
        let fakePEM = "-----BEGIN CERTIFICATE REQUEST-----\nZmFrZQ==\n-----END CERTIFICATE REQUEST-----\n"
        let data = try buildClientCSRBody(csrName: "test-csr", csrPEM: fakePEM)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["kind"] as? String == "CertificateSigningRequest")
        #expect(json?["apiVersion"] as? String == "certificates.k8s.io/v1")
    }
}
