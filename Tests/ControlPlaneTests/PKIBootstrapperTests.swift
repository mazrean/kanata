// PKIBootstrapperTests — PKIBootstrapper unit tests
//
// Coverage:
//   - ensurePKI idempotency: calling twice does not regenerate existing files (mtime unchanged)
//   - all 14 required files are present
//   - generated cert CN / O (admin is system:masters) / SAN / EKU / basicConstraints validation
//
// Test framework: Swift Testing (import Testing, @Suite/@Test/#expect)
// Style: follows Tests/ControlPlaneTests/ControlPlaneStaticPodsTests.swift

import ControlPlane
import Foundation
import Logging
import SwiftASN1
import Testing
import X509

// MARK: - DN access helpers

/// Returns the attribute value for the given OID from a DistinguishedName as a String.
private func dnAttribute(_ dn: DistinguishedName, oid: ASN1ObjectIdentifier) -> String? {
    dn.flatMap { $0 }.first(where: { $0.type == oid }).map { $0.value.description }
}

// MARK: - File existence tests

@Suite("PKIBootstrapper.ensurePKI — generated files")
struct PKIBootstrapperFileTests {
    private let logger = Logger(label: "test.pki.files")

    private func makeTmpPKIDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pki-test-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Required file list per design contract section A.
    private let expectedFiles: [String] = [
        "ca.crt", "ca.key",
        "etcd/ca.crt", "etcd/ca.key",
        "front-proxy-ca.crt", "front-proxy-ca.key",
        "sa.key", "sa.pub",
        "apiserver.crt", "apiserver.key",
        "apiserver-kubelet-client.crt", "apiserver-kubelet-client.key",
        "front-proxy-client.crt", "front-proxy-client.key",
        "etcd/server.crt", "etcd/server.key",
        "etcd/peer.crt", "etcd/peer.key",
        "etcd/healthcheck-client.crt", "etcd/healthcheck-client.key",
        "apiserver-etcd-client.crt", "apiserver-etcd-client.key",
        "controller-manager.crt", "controller-manager.key",
        "scheduler.crt", "scheduler.key",
        "admin.crt", "admin.key",
    ]

    @Test("ensurePKI: all required files are generated")
    func allFilesGenerated() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        for rel in expectedFiles {
            let path = (pkiDir as NSString).appendingPathComponent(rel)
            #expect(
                FileManager.default.fileExists(atPath: path),
                "File does not exist: \(rel)"
            )
        }
    }
}

// MARK: - Idempotency tests

@Suite("PKIBootstrapper.ensurePKI — idempotency")
struct PKIBootstrapperIdempotencyTests {
    private let logger = Logger(label: "test.pki.idempotency")

    private func makeTmpPKIDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pki-idem-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("ensurePKI: calling twice does not change the mtime of existing files (idempotent)")
    func idempotentOnSecondCall() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        let apiserverIP = "192.168.210.2"
        let etcdIP = "192.168.210.3"

        // First call
        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        // Record mtime of representative files
        let probeFiles = ["ca.crt", "admin.crt", "etcd/ca.crt", "apiserver.crt"]
        var mtimesBefore: [String: Date] = [:]
        for rel in probeFiles {
            let path = (pkiDir as NSString).appendingPathComponent(rel)
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            mtimesBefore[rel] = attrs[.modificationDate] as? Date
        }

        // Wait briefly to ensure mtime granularity
        Thread.sleep(forTimeInterval: 1.1)

        // Second call
        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        // Verify mtime has not changed
        for rel in probeFiles {
            let path = (pkiDir as NSString).appendingPathComponent(rel)
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            let mtimeAfter = attrs[.modificationDate] as? Date
            #expect(
                mtimesBefore[rel] == mtimeAfter,
                "Second call regenerated \(rel) (before=\(String(describing: mtimesBefore[rel])), after=\(String(describing: mtimeAfter)))"
            )
        }
    }

    @Test("ensurePKI: file content (bytes) does not change on the second call")
    func idempotentContentUnchanged() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        let apiserverIP = "192.168.210.2"
        let etcdIP = "192.168.210.3"

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        let probeFiles = ["ca.crt", "admin.crt", "etcd/ca.crt"]
        var contentsBefore: [String: Data] = [:]
        for rel in probeFiles {
            let path = (pkiDir as NSString).appendingPathComponent(rel)
            contentsBefore[rel] = try Data(contentsOf: URL(fileURLWithPath: path))
        }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        for rel in probeFiles {
            let path = (pkiDir as NSString).appendingPathComponent(rel)
            let contentsAfter = try Data(contentsOf: URL(fileURLWithPath: path))
            #expect(
                contentsBefore[rel] == contentsAfter,
                "Second call changed the content of \(rel)"
            )
        }
    }
}

// MARK: - Certificate content tests

@Suite("PKIBootstrapper.ensurePKI — certificate content")
struct PKIBootstrapperCertContentTests {
    private let logger = Logger(label: "test.pki.content")

    private func makeTmpPKIDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pki-cert-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func loadCert(pkiDir: String, rel: String) throws -> Certificate {
        let path = (pkiDir as NSString).appendingPathComponent(rel)
        let pem = try String(contentsOfFile: path, encoding: .utf8)
        return try Certificate(pemEncoded: pem)
    }

    @Test("ca.crt: CN=kubernetes, basicConstraints=CA")
    func clusterCABasicConstraints() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "ca.crt")

        let cn = dnAttribute(cert.subject, oid: .RDNAttributeType.commonName)
        #expect(cn == "kubernetes", "ca.crt CN is not kubernetes: \(String(describing: cn))")

        // basicConstraints — CA:true
        if let bcExt = try cert.extensions.basicConstraints {
            switch bcExt {
            case .isCertificateAuthority:
                break  // OK
            default:
                Issue.record("ca.crt basicConstraints is not CA:true")
            }
        } else {
            Issue.record("ca.crt has no basicConstraints extension")
        }
    }

    @Test("etcd/ca.crt: CN=etcd-ca, basicConstraints=CA")
    func etcdCABasicConstraints() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "etcd/ca.crt")
        let cn = dnAttribute(cert.subject, oid: .RDNAttributeType.commonName)
        #expect(cn == "etcd-ca", "etcd/ca.crt CN is not etcd-ca: \(String(describing: cn))")

        if let bcExt = try cert.extensions.basicConstraints {
            switch bcExt {
            case .isCertificateAuthority:
                break
            default:
                Issue.record("etcd/ca.crt basicConstraints is not CA:true")
            }
        } else {
            Issue.record("etcd/ca.crt has no basicConstraints extension")
        }
    }

    @Test("front-proxy-ca.crt: CN=front-proxy-ca, basicConstraints=CA")
    func frontProxyCABasicConstraints() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "front-proxy-ca.crt")
        let cn = dnAttribute(cert.subject, oid: .RDNAttributeType.commonName)
        #expect(cn == "front-proxy-ca", "front-proxy-ca.crt CN is invalid: \(String(describing: cn))")

        if let bcExt = try cert.extensions.basicConstraints {
            switch bcExt {
            case .isCertificateAuthority:
                break
            default:
                Issue.record("front-proxy-ca.crt basicConstraints is not CA:true")
            }
        } else {
            Issue.record("front-proxy-ca.crt has no basicConstraints extension")
        }
    }

    @Test("admin.crt: CN=kubernetes-admin, O=system:masters, EKU=clientAuth")
    func adminCertCNAndOrg() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "admin.crt")

        let cn = dnAttribute(cert.subject, oid: .RDNAttributeType.commonName)
        #expect(cn == "kubernetes-admin", "admin.crt CN is invalid: \(String(describing: cn))")

        let org = dnAttribute(cert.subject, oid: .RDNAttributeType.organizationName)
        #expect(org == "system:masters", "admin.crt O is not system:masters: \(String(describing: org))")

        // EKU: clientAuth
        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.clientAuth), "admin.crt EKU does not contain clientAuth")
        } else {
            Issue.record("admin.crt has no EKU extension")
        }
    }

    @Test("apiserver.crt: CN=kube-apiserver, EKU=serverAuth, SAN contains apiserverIP/127.0.0.1/10.96.0.1/4 DNS names")
    func apiserverCertSANAndEKU() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        let apiserverIP = "192.168.210.2"
        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "apiserver.crt")

        let cn = dnAttribute(cert.subject, oid: .RDNAttributeType.commonName)
        #expect(cn == "kube-apiserver", "apiserver.crt CN is invalid: \(String(describing: cn))")

        // EKU: serverAuth
        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.serverAuth), "apiserver.crt EKU does not contain serverAuth")
        } else {
            Issue.record("apiserver.crt has no EKU extension")
        }

        // SAN
        if let san = try cert.extensions.subjectAlternativeNames {
            let ipStrings = san.compactMap { name -> String? in
                guard case .ipAddress(let octet) = name else { return nil }
                let bytes = octet.bytes
                guard bytes.count == 4 else { return nil }
                return bytes.map { String($0) }.joined(separator: ".")
            }
            let dnsNames = san.compactMap { name -> String? in
                guard case .dnsName(let dnsString) = name else { return nil }
                return dnsString
            }

            #expect(ipStrings.contains(apiserverIP), "apiserver.crt SAN does not contain apiserverIP")
            #expect(ipStrings.contains("127.0.0.1"), "apiserver.crt SAN does not contain 127.0.0.1")
            #expect(ipStrings.contains("10.96.0.1"), "apiserver.crt SAN does not contain 10.96.0.1")
            #expect(dnsNames.contains("kubernetes"), "apiserver.crt SAN does not contain DNS:kubernetes")
            #expect(dnsNames.contains("kubernetes.default"), "apiserver.crt SAN does not contain DNS:kubernetes.default")
            #expect(dnsNames.contains("kubernetes.default.svc"), "apiserver.crt SAN does not contain kubernetes.default.svc")
            #expect(
                dnsNames.contains("kubernetes.default.svc.cluster.local"), "apiserver.crt SAN does not contain kubernetes.default.svc.cluster.local")
        } else {
            Issue.record("apiserver.crt has no SAN extension")
        }
    }

    @Test("etcd/server.crt: EKU=serverAuth+clientAuth, SAN contains etcdIP/127.0.0.1/localhost")
    func etcdServerCertSANAndEKU() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        let etcdIP = "192.168.210.3"
        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: etcdIP,
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "etcd/server.crt")

        // EKU: serverAuth + clientAuth
        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.serverAuth), "etcd/server.crt EKU does not contain serverAuth")
            #expect(eku.contains(.clientAuth), "etcd/server.crt EKU does not contain clientAuth")
        } else {
            Issue.record("etcd/server.crt has no EKU extension")
        }

        // SAN
        if let san = try cert.extensions.subjectAlternativeNames {
            let ipStrings = san.compactMap { name -> String? in
                guard case .ipAddress(let octet) = name else { return nil }
                let bytes = octet.bytes
                guard bytes.count == 4 else { return nil }
                return bytes.map { String($0) }.joined(separator: ".")
            }
            let dnsNames = san.compactMap { name -> String? in
                guard case .dnsName(let dnsString) = name else { return nil }
                return dnsString
            }

            #expect(ipStrings.contains(etcdIP), "etcd/server.crt SAN does not contain etcdIP")
            #expect(ipStrings.contains("127.0.0.1"), "etcd/server.crt SAN does not contain 127.0.0.1")
            #expect(dnsNames.contains("localhost"), "etcd/server.crt SAN does not contain localhost")
        } else {
            Issue.record("etcd/server.crt has no SAN extension")
        }
    }

    @Test("controller-manager.crt: CN=system:kube-controller-manager, EKU=clientAuth")
    func controllerManagerCert() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "controller-manager.crt")
        let cn = dnAttribute(cert.subject, oid: .RDNAttributeType.commonName)
        #expect(cn == "system:kube-controller-manager", "controller-manager.crt CN is invalid: \(String(describing: cn))")

        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.clientAuth), "controller-manager.crt EKU does not contain clientAuth")
        } else {
            Issue.record("controller-manager.crt has no EKU extension")
        }
    }

    @Test("scheduler.crt: CN=system:kube-scheduler, EKU=clientAuth")
    func schedulerCert() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let cert = try loadCert(pkiDir: pkiDir, rel: "scheduler.crt")
        let cn = dnAttribute(cert.subject, oid: .RDNAttributeType.commonName)
        #expect(cn == "system:kube-scheduler", "scheduler.crt CN is invalid: \(String(describing: cn))")

        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.clientAuth), "scheduler.crt EKU does not contain clientAuth")
        } else {
            Issue.record("scheduler.crt has no EKU extension")
        }
    }

    @Test("Validity: all CA certs are valid for approximately 3650 days")
    func certValidity3650Days() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: "192.168.210.2",
            etcdIP: "192.168.210.3",
            logger: logger
        )

        let caCerts = ["ca.crt", "etcd/ca.crt", "front-proxy-ca.crt"]
        let now = Date()
        let expectedMinDays: TimeInterval = 3640 * 86400  // 10-day margin below 3650 days

        for rel in caCerts {
            let cert = try loadCert(pkiDir: pkiDir, rel: rel)
            let notAfter = cert.notValidAfter
            let remaining = notAfter.timeIntervalSince(now)
            #expect(
                remaining >= expectedMinDays,
                "\(rel) validity is less than 3650 days: \(remaining / 86400) days"
            )
        }
    }
}
