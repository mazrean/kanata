// PKIBootstrapperTests — PKIBootstrapper ユニットテスト
//
// 対象:
//   - ensurePKI の冪等性: 2 回呼んで既存ファイルが再生成されない（mtime 同一）
//   - 14 種すべてのファイルが存在すること
//   - 生成 cert の CN / O(admin は system:masters) / SAN / EKU / basicConstraints 検証
//
// テストフレームワーク: Swift Testing (import Testing, @Suite/@Test/#expect)
// スタイル: Tests/ControlPlaneTests/ControlPlaneStaticPodsTests.swift に準拠

import ControlPlane
import Foundation
import Logging
import SwiftASN1
import Testing
import X509

// MARK: - DN アクセスヘルパー

/// DistinguishedName から指定 OID の属性値を文字列として返す。
private func dnAttribute(_ dn: DistinguishedName, oid: ASN1ObjectIdentifier) -> String? {
    dn.flatMap { $0 }.first(where: { $0.type == oid }).map { $0.value.description }
}

// MARK: - ファイル存在テスト

@Suite("PKIBootstrapper.ensurePKI — 生成ファイル")
struct PKIBootstrapperFileTests {
    private let logger = Logger(label: "test.pki.files")

    private func makeTmpPKIDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pki-test-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 設計契約 §担当 A に準拠した必要ファイルリスト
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

    @Test("ensurePKI: 必要な全ファイルが生成される")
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
                "ファイルが存在しない: \(rel)"
            )
        }
    }
}

// MARK: - 冪等性テスト

@Suite("PKIBootstrapper.ensurePKI — 冪等性")
struct PKIBootstrapperIdempotencyTests {
    private let logger = Logger(label: "test.pki.idempotency")

    private func makeTmpPKIDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pki-idem-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("ensurePKI: 2 回呼んで既存ファイルの mtime が変わらない（冪等）")
    func idempotentOnSecondCall() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        let apiserverIP = "192.168.210.2"
        let etcdIP      = "192.168.210.3"

        // 1 回目
        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        // 代表的なファイルの mtime を記録
        let probeFiles = ["ca.crt", "admin.crt", "etcd/ca.crt", "apiserver.crt"]
        var mtimesBefore: [String: Date] = [:]
        for rel in probeFiles {
            let path = (pkiDir as NSString).appendingPathComponent(rel)
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            mtimesBefore[rel] = attrs[.modificationDate] as? Date
        }

        // 少し待って mtime の粒度を確保
        Thread.sleep(forTimeInterval: 1.1)

        // 2 回目
        try PKIBootstrapper.ensurePKI(
            pkiDir: pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        // mtime が変わっていないことを確認
        for rel in probeFiles {
            let path = (pkiDir as NSString).appendingPathComponent(rel)
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            let mtimeAfter = attrs[.modificationDate] as? Date
            #expect(
                mtimesBefore[rel] == mtimeAfter,
                "2 回目の呼び出しで \(rel) が再生成された (before=\(String(describing: mtimesBefore[rel])), after=\(String(describing: mtimeAfter)))"
            )
        }
    }

    @Test("ensurePKI: 2 回目呼び出しでファイル内容（バイト）が変わらない")
    func idempotentContentUnchanged() throws {
        let pkiDir = try makeTmpPKIDir()
        defer { try? FileManager.default.removeItem(atPath: pkiDir) }

        let apiserverIP = "192.168.210.2"
        let etcdIP      = "192.168.210.3"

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
                "2 回目の呼び出しで \(rel) の内容が変わった"
            )
        }
    }
}

// MARK: - 証明書内容テスト

@Suite("PKIBootstrapper.ensurePKI — 証明書内容")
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

    @Test("ca.crt: CN=kubernetes、basicConstraints=CA")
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
        #expect(cn == "kubernetes", "ca.crt の CN が kubernetes でない: \(String(describing: cn))")

        // basicConstraints — CA:true
        if let bcExt = try cert.extensions.basicConstraints {
            switch bcExt {
            case .isCertificateAuthority:
                break // OK
            default:
                Issue.record("ca.crt の basicConstraints が CA:true でない")
            }
        } else {
            Issue.record("ca.crt に basicConstraints 拡張がない")
        }
    }

    @Test("etcd/ca.crt: CN=etcd-ca、basicConstraints=CA")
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
        #expect(cn == "etcd-ca", "etcd/ca.crt の CN が etcd-ca でない: \(String(describing: cn))")

        if let bcExt = try cert.extensions.basicConstraints {
            switch bcExt {
            case .isCertificateAuthority:
                break
            default:
                Issue.record("etcd/ca.crt の basicConstraints が CA:true でない")
            }
        } else {
            Issue.record("etcd/ca.crt に basicConstraints 拡張がない")
        }
    }

    @Test("front-proxy-ca.crt: CN=front-proxy-ca、basicConstraints=CA")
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
        #expect(cn == "front-proxy-ca", "front-proxy-ca.crt の CN が不正: \(String(describing: cn))")

        if let bcExt = try cert.extensions.basicConstraints {
            switch bcExt {
            case .isCertificateAuthority:
                break
            default:
                Issue.record("front-proxy-ca.crt の basicConstraints が CA:true でない")
            }
        } else {
            Issue.record("front-proxy-ca.crt に basicConstraints 拡張がない")
        }
    }

    @Test("admin.crt: CN=kubernetes-admin、O=system:masters、EKU=clientAuth")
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
        #expect(cn == "kubernetes-admin", "admin.crt の CN が不正: \(String(describing: cn))")

        let org = dnAttribute(cert.subject, oid: .RDNAttributeType.organizationName)
        #expect(org == "system:masters", "admin.crt の O が system:masters でない: \(String(describing: org))")

        // EKU: clientAuth
        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.clientAuth), "admin.crt の EKU に clientAuth がない")
        } else {
            Issue.record("admin.crt に EKU 拡張がない")
        }
    }

    @Test("apiserver.crt: CN=kube-apiserver、EKU=serverAuth、SAN に apiserverIP/127.0.0.1/10.96.0.1/DNS×4")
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
        #expect(cn == "kube-apiserver", "apiserver.crt の CN が不正: \(String(describing: cn))")

        // EKU: serverAuth
        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.serverAuth), "apiserver.crt の EKU に serverAuth がない")
        } else {
            Issue.record("apiserver.crt に EKU 拡張がない")
        }

        // SAN
        if let san = try cert.extensions.subjectAlternativeNames {
            let ipStrings = san.compactMap { name -> String? in
                guard case .ipAddress(let octet) = name else { return nil }
                let b = octet.bytes
                guard b.count == 4 else { return nil }
                return b.map { String($0) }.joined(separator: ".")
            }
            let dnsNames = san.compactMap { name -> String? in
                guard case .dnsName(let s) = name else { return nil }
                return s
            }

            #expect(ipStrings.contains(apiserverIP), "apiserver.crt SAN に apiserverIP がない")
            #expect(ipStrings.contains("127.0.0.1"), "apiserver.crt SAN に 127.0.0.1 がない")
            #expect(ipStrings.contains("10.96.0.1"), "apiserver.crt SAN に 10.96.0.1 がない")
            #expect(dnsNames.contains("kubernetes"), "apiserver.crt SAN に DNS:kubernetes がない")
            #expect(dnsNames.contains("kubernetes.default"), "apiserver.crt SAN に DNS:kubernetes.default がない")
            #expect(dnsNames.contains("kubernetes.default.svc"), "apiserver.crt SAN に kubernetes.default.svc がない")
            #expect(dnsNames.contains("kubernetes.default.svc.cluster.local"), "apiserver.crt SAN に kubernetes.default.svc.cluster.local がない")
        } else {
            Issue.record("apiserver.crt に SAN 拡張がない")
        }
    }

    @Test("etcd/server.crt: EKU=serverAuth+clientAuth、SAN に etcdIP/127.0.0.1/localhost")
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
            #expect(eku.contains(.serverAuth), "etcd/server.crt EKU に serverAuth がない")
            #expect(eku.contains(.clientAuth), "etcd/server.crt EKU に clientAuth がない")
        } else {
            Issue.record("etcd/server.crt に EKU 拡張がない")
        }

        // SAN
        if let san = try cert.extensions.subjectAlternativeNames {
            let ipStrings = san.compactMap { name -> String? in
                guard case .ipAddress(let octet) = name else { return nil }
                let b = octet.bytes
                guard b.count == 4 else { return nil }
                return b.map { String($0) }.joined(separator: ".")
            }
            let dnsNames = san.compactMap { name -> String? in
                guard case .dnsName(let s) = name else { return nil }
                return s
            }

            #expect(ipStrings.contains(etcdIP), "etcd/server.crt SAN に etcdIP がない")
            #expect(ipStrings.contains("127.0.0.1"), "etcd/server.crt SAN に 127.0.0.1 がない")
            #expect(dnsNames.contains("localhost"), "etcd/server.crt SAN に localhost がない")
        } else {
            Issue.record("etcd/server.crt に SAN 拡張がない")
        }
    }

    @Test("controller-manager.crt: CN=system:kube-controller-manager、EKU=clientAuth")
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
        #expect(cn == "system:kube-controller-manager", "controller-manager.crt の CN が不正: \(String(describing: cn))")

        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.clientAuth), "controller-manager.crt EKU に clientAuth がない")
        } else {
            Issue.record("controller-manager.crt に EKU 拡張がない")
        }
    }

    @Test("scheduler.crt: CN=system:kube-scheduler、EKU=clientAuth")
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
        #expect(cn == "system:kube-scheduler", "scheduler.crt の CN が不正: \(String(describing: cn))")

        if let eku = try cert.extensions.extendedKeyUsage {
            #expect(eku.contains(.clientAuth), "scheduler.crt EKU に clientAuth がない")
        } else {
            Issue.record("scheduler.crt に EKU 拡張がない")
        }
    }

    @Test("有効期限: 全 CA cert が約 3650 日先まで有効")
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
        let expectedMinDays: TimeInterval = 3640 * 86400 // 3650 日より 10 日短いマージン

        for rel in caCerts {
            let cert = try loadCert(pkiDir: pkiDir, rel: rel)
            let notAfter = cert.notValidAfter
            let remaining = notAfter.timeIntervalSince(now)
            #expect(
                remaining >= expectedMinDays,
                "\(rel) の有効期限が 3650 日未満: \(remaining / 86400) 日"
            )
        }
    }
}
