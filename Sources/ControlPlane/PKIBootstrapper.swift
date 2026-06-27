import Foundation
import Logging
import SwiftASN1
import X509
import _CryptoExtras

// MARK: - PKIBootstrapper

/// Native Swift implementation equivalent to PKI generation steps 1–14 in cp-bootstrap.sh.
/// Does not shell out to openssl.
public enum PKIBootstrapper {

    // MARK: - Errors

    public struct PKIError: Error, CustomStringConvertible {
        public let description: String
    }

    // MARK: - Public API

    /// Idempotently generates a full PKI suite into pkiDir.
    /// Each certificate is skipped if both .crt and .key already exist (idempotent).
    /// Fully equivalent to PKI generation steps 1–14 in cp-bootstrap.sh:
    ///   CN / O / SAN / extendedKeyUsage / basicConstraints / validity period.
    public static func ensurePKI(
        pkiDir: String,
        apiserverIP: String,
        etcdIP: String,
        logger: Logger
    ) throws {
        let fm = FileManager.default

        // Create pkiDir and pkiDir/etcd
        try fm.createDirectory(atPath: pkiDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: pkiDir + "/etcd", withIntermediateDirectories: true)

        logger.info("PKIBootstrapper: PKI generation started", metadata: ["pkiDir": "\(pkiDir)"])

        // 1. cluster CA (CN=kubernetes)
        let (clusterCAKey, clusterCACert) = try ensureCA(
            prefix: pkiDir + "/ca",
            cn: "kubernetes",
            logger: logger
        )

        // 2. etcd CA (CN=etcd-ca)
        let (etcdCAKey, etcdCACert) = try ensureCA(
            prefix: pkiDir + "/etcd/ca",
            cn: "etcd-ca",
            logger: logger
        )

        // 3. front-proxy CA (CN=front-proxy-ca)
        let (frontProxyCAKey, frontProxyCACert) = try ensureCA(
            prefix: pkiDir + "/front-proxy-ca",
            cn: "front-proxy-ca",
            logger: logger
        )

        // 4. SA key pair (RSA 2048): sa.key / sa.pub
        try ensureSAKeyPair(pkiDir: pkiDir, logger: logger)

        // 5. apiserver (SAN: IP + DNS names, EKU: serverAuth)
        let apiserverSAN: [GeneralName] = [
            .ipAddress(try ipOctetString(apiserverIP)),
            .ipAddress(try ipOctetString("127.0.0.1")),
            .ipAddress(try ipOctetString("10.96.0.1")),
            .dnsName("kubernetes"),
            .dnsName("kubernetes.default"),
            .dnsName("kubernetes.default.svc"),
            .dnsName("kubernetes.default.svc.cluster.local"),
        ]
        try ensureCert(
            caKey: clusterCAKey, caCert: clusterCACert,
            prefix: pkiDir + "/apiserver",
            cn: "kube-apiserver",
            org: nil,
            san: apiserverSAN,
            ekuUsages: [.serverAuth],
            logger: logger
        )

        // 6. apiserver-kubelet-client (EKU: clientAuth)
        try ensureCert(
            caKey: clusterCAKey, caCert: clusterCACert,
            prefix: pkiDir + "/apiserver-kubelet-client",
            cn: "kube-apiserver-kubelet-client",
            org: nil,
            san: [],
            ekuUsages: [.clientAuth],
            logger: logger
        )

        // 7. front-proxy-client (EKU: clientAuth)
        try ensureCert(
            caKey: frontProxyCAKey, caCert: frontProxyCACert,
            prefix: pkiDir + "/front-proxy-client",
            cn: "front-proxy-client",
            org: nil,
            san: [],
            ekuUsages: [.clientAuth],
            logger: logger
        )

        // 8. etcd/server (SAN: IP + DNS names, EKU: serverAuth + clientAuth)
        let etcdSAN: [GeneralName] = [
            .ipAddress(try ipOctetString(etcdIP)),
            .ipAddress(try ipOctetString("127.0.0.1")),
            .dnsName("localhost"),
        ]
        try ensureCert(
            caKey: etcdCAKey, caCert: etcdCACert,
            prefix: pkiDir + "/etcd/server",
            cn: "etcd-server",
            org: nil,
            san: etcdSAN,
            ekuUsages: [.serverAuth, .clientAuth],
            logger: logger
        )

        // 9. etcd/peer (SAN: same as etcd/server, EKU: serverAuth + clientAuth)
        try ensureCert(
            caKey: etcdCAKey, caCert: etcdCACert,
            prefix: pkiDir + "/etcd/peer",
            cn: "etcd-peer",
            org: nil,
            san: etcdSAN,
            ekuUsages: [.serverAuth, .clientAuth],
            logger: logger
        )

        // 10. etcd/healthcheck-client (EKU: clientAuth)
        try ensureCert(
            caKey: etcdCAKey, caCert: etcdCACert,
            prefix: pkiDir + "/etcd/healthcheck-client",
            cn: "kube-etcd-healthcheck-client",
            org: nil,
            san: [],
            ekuUsages: [.clientAuth],
            logger: logger
        )

        // 11. apiserver-etcd-client (EKU: clientAuth)
        try ensureCert(
            caKey: etcdCAKey, caCert: etcdCACert,
            prefix: pkiDir + "/apiserver-etcd-client",
            cn: "kube-apiserver-etcd-client",
            org: nil,
            san: [],
            ekuUsages: [.clientAuth],
            logger: logger
        )

        // 12. controller-manager (CN=system:kube-controller-manager, EKU: clientAuth)
        try ensureCert(
            caKey: clusterCAKey, caCert: clusterCACert,
            prefix: pkiDir + "/controller-manager",
            cn: "system:kube-controller-manager",
            org: nil,
            san: [],
            ekuUsages: [.clientAuth],
            logger: logger
        )

        // 13. scheduler (CN=system:kube-scheduler, EKU: clientAuth)
        try ensureCert(
            caKey: clusterCAKey, caCert: clusterCACert,
            prefix: pkiDir + "/scheduler",
            cn: "system:kube-scheduler",
            org: nil,
            san: [],
            ekuUsages: [.clientAuth],
            logger: logger
        )

        // 14. admin (O=system:masters/CN=kubernetes-admin, EKU: clientAuth)
        try ensureCert(
            caKey: clusterCAKey, caCert: clusterCACert,
            prefix: pkiDir + "/admin",
            cn: "kubernetes-admin",
            org: "system:masters",
            san: [],
            ekuUsages: [.clientAuth],
            logger: logger
        )

        logger.info("PKIBootstrapper: PKI generation complete", metadata: ["pkiDir": "\(pkiDir)"])
    }

    // MARK: - Internal helpers

    /// Idempotently generates a CA certificate. Loads and returns existing files if already present.
    /// - Returns: (private key, CA certificate)
    @discardableResult
    private static func ensureCA(
        prefix: String,
        cn: String,
        logger: Logger
    ) throws -> (_RSA.Signing.PrivateKey, Certificate) {
        let crtPath = prefix + ".crt"
        let keyPath = prefix + ".key"

        if fileExists(crtPath) && fileExists(keyPath) {
            logger.info("PKIBootstrapper: CA already exists, skipping", metadata: ["path": "\(crtPath)"])
            // Load existing files and return them.
            let keyPEM = try String(contentsOfFile: keyPath, encoding: .utf8)
            let crtPEM = try String(contentsOfFile: crtPath, encoding: .utf8)
            let key = try _RSA.Signing.PrivateKey(pemRepresentation: keyPEM)
            let cert = try Certificate(pemEncoded: crtPEM)
            return (key, cert)
        }

        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let now = Date()
        let notAfter = Calendar.current.date(byAdding: .day, value: 3650, to: now)!

        let subject = try DistinguishedName {
            CommonName(cn)
        }

        let extensions = try Certificate.Extensions {
            Critical(
                BasicConstraints.isCertificateAuthority(maxPathLength: nil)
            )
            Critical(
                KeyUsage(keyCertSign: true, cRLSign: true)
            )
        }

        let cert = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: .init(key.publicKey),
            notValidBefore: now,
            notValidAfter: notAfter,
            issuer: subject,
            subject: subject,
            signatureAlgorithm: .sha256WithRSAEncryption,
            extensions: extensions,
            issuerPrivateKey: .init(key)
        )

        try writeKey(key.pemRepresentation, to: keyPath)
        try writeCert(cert, to: crtPath)

        logger.info("PKIBootstrapper: CA generated", metadata: ["path": "\(crtPath)"])
        return (key, cert)
    }

    /// Idempotently generates the SA key pair (sa.key / sa.pub).
    /// Skips if sa.key already exists.
    private static func ensureSAKeyPair(pkiDir: String, logger: Logger) throws {
        let keyPath = pkiDir + "/sa.key"
        let pubPath = pkiDir + "/sa.pub"

        if fileExists(keyPath) && fileExists(pubPath) {
            logger.info("PKIBootstrapper: SA key pair already exists, skipping")
            return
        }

        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)

        // Private key PEM (PKCS#1/PKCS#8 format)
        try writeKey(key.pemRepresentation, to: keyPath)

        // Public key PEM
        try writeKey(key.publicKey.pemRepresentation, to: pubPath)

        logger.info("PKIBootstrapper: SA key pair generated")
    }

    /// Idempotently generates a leaf certificate.
    private static func ensureCert(
        caKey: _RSA.Signing.PrivateKey,
        caCert: Certificate,
        prefix: String,
        cn: String,
        org: String?,
        san: [GeneralName],
        ekuUsages: [ExtendedKeyUsage.Usage],
        logger: Logger
    ) throws {
        let crtPath = prefix + ".crt"
        let keyPath = prefix + ".key"

        if fileExists(crtPath) && fileExists(keyPath) {
            logger.info("PKIBootstrapper: certificate already exists, skipping", metadata: ["path": "\(crtPath)"])
            return
        }

        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let now = Date()
        let notAfter = Calendar.current.date(byAdding: .day, value: 3650, to: now)!

        let subject: DistinguishedName
        if let org {
            subject = try DistinguishedName {
                OrganizationName(org)
                CommonName(cn)
            }
        } else {
            subject = try DistinguishedName {
                CommonName(cn)
            }
        }

        var extensionList: [Certificate.Extension] = []

        if !san.isEmpty {
            let sanExt = SubjectAlternativeNames(san)
            extensionList.append(try Certificate.Extension(sanExt, critical: false))
        }

        if !ekuUsages.isEmpty {
            let eku = try ExtendedKeyUsage(ekuUsages)
            extensionList.append(try Certificate.Extension(eku, critical: false))
        }

        let extensions = try Certificate.Extensions(extensionList)

        let cert = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: .init(key.publicKey),
            notValidBefore: now,
            notValidAfter: notAfter,
            issuer: caCert.subject,
            subject: subject,
            signatureAlgorithm: .sha256WithRSAEncryption,
            extensions: extensions,
            issuerPrivateKey: .init(caKey)
        )

        try writeKey(key.pemRepresentation, to: keyPath)
        try writeCert(cert, to: crtPath)

        logger.info("PKIBootstrapper: certificate generated", metadata: ["path": "\(crtPath)"])
    }

    // MARK: - File I/O

    private static func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    /// Writes the key PEM to `path` with permission 0600.
    private static func writeKey(_ pem: String, to path: String) throws {
        guard let data = pem.data(using: .utf8) else {
            throw PKIError(description: "PEM encoding failed: \(path)")
        }
        FileManager.default.createFile(
            atPath: path, contents: data,
            attributes: [
                .posixPermissions: 0o600 as NSNumber
            ])
        // createFile handles overwrites, but re-apply attributes to be safe.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600 as NSNumber],
            ofItemAtPath: path
        )
    }

    /// Serializes a Certificate to PEM format and writes it to `path`.
    private static func writeCert(_ cert: Certificate, to path: String) throws {
        let pem = try cert.serializeAsPEM()
        guard let data = pem.pemString.data(using: .utf8) else {
            throw PKIError(description: "PEM encoding failed: \(path)")
        }
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// Converts an IPv4 address string to a 4-byte OctetString for use in GeneralName.ipAddress.
    private static func ipOctetString(_ ip: String) throws -> ASN1OctetString {
        let parts = ip.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else {
            throw PKIError(description: "invalid IPv4 address: \(ip)")
        }
        return ASN1OctetString(contentBytes: ArraySlice(parts))
    }
}
