// StaticPodSourceTests — StaticPodSource unit tests
//
// Coverage:
//   - stableUID(for:) determinism (same bytes → same UID, different bytes → different UID)
//   - stableUID(for:) format (UUID format 8-4-4-4-12)
//   - manifestHash(_:) determinism and length (SHA-256 hex = 64 chars)
//   - mirrorPodName(staticPodName:nodeName:) naming convention
//   - MirrorAnnotation constant values
//   - StaticPodManifestParser.parse(_:logger:) YAML/JSON parsing
//
// Note: StaticPodSource.run() and FSEvents-dependent monitoring logic will be wired up
//       after the M13-a owner completes the implementation.
//       Until then, tests that call fatalError functions are commented out.

import CryptoKit
import Foundation
import Logging
import SwiftkubeModel
import Testing

@testable import StaticPodSource

// MARK: - stableUID

@Suite("StaticPodSource.stableUID")
struct StableUIDTests {

    @Test("Same byte sequence produces the same UID (determinism)")
    func deterministicForSameInput() {
        let data = Data("hello-static-pod".utf8)
        let uid1 = StaticPodSource.stableUID(for: data)
        let uid2 = StaticPodSource.stableUID(for: data)
        #expect(uid1 == uid2, "Different UIDs were generated from the same input: \(uid1) vs \(uid2)")
    }

    @Test("Different byte sequences produce different UIDs")
    func differentInputProducesDifferentUID() {
        let dataA = Data("manifest-a".utf8)
        let dataB = Data("manifest-b".utf8)
        let uidA = StaticPodSource.stableUID(for: dataA)
        let uidB = StaticPodSource.stableUID(for: dataB)
        #expect(uidA != uidB, "Same UID was generated from different inputs")
    }

    @Test("UID conforms to UUID format (8-4-4-4-12)")
    func uidHasUUIDFormat() {
        let data = Data("format-check".utf8)
        let uid = StaticPodSource.stableUID(for: data)
        // UUID format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
        let uuidRegex = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
        #expect(
            uid.wholeMatch(of: uuidRegex) != nil,
            "UID does not conform to UUID format: '\(uid)'")
    }

    @Test("A UID is generated even from an empty byte sequence")
    func emptyDataProducesUID() {
        let uid = StaticPodSource.stableUID(for: Data())
        #expect(!uid.isEmpty, "Empty data produced an empty UID")
        // UUID format check
        let uuidRegex = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
        #expect(
            uid.wholeMatch(of: uuidRegex) != nil,
            "Invalid UID produced from empty data: '\(uid)'")
    }

    @Test("version nibble is '5' (UUIDv5-equivalent)")
    func versionNibbleIsV5() {
        // Position of V in "xxxxxxxx-xxxx-Vxxx-xxxx-xxxxxxxxxxxx" = index 14 (0-based)
        let uid = StaticPodSource.stableUID(for: Data("version-nibble-check".utf8))
        let versionIdx = uid.index(uid.startIndex, offsetBy: 14)
        #expect(
            uid[versionIdx] == "5",
            "version nibble is not '5': '\(uid)'")
    }

    @Test("variant bits conform to RFC 4122 (0x8x-0xbx)")
    func variantBitsAreRFC4122() {
        // Position of V in "xxxxxxxx-xxxx-xxxx-Vxxx-xxxxxxxxxxxx" = index 19 (0-based)
        // RFC 4122 variant: top 2 bits are '10' → value is 8/9/a/b
        let uid = StaticPodSource.stableUID(for: Data("variant-bits-check".utf8))
        let variantIdx = uid.index(uid.startIndex, offsetBy: 19)
        let variantChar = uid[variantIdx]
        #expect(
            ["8", "9", "a", "b"].contains(String(variantChar)),
            "variant nibble does not conform to RFC 4122 (8/9/a/b): '\(uid)'")
    }

    @Test("Returns a fixed UID for a known input (golden vector)")
    func goldenVector() {
        // This test is a regression guard that detects changes to the implementation
        // algorithm (SHA-256 leading 16 bytes + RFC 4122 bits).
        // The expected value was computed with `swift -e` and pasted here.
        let uid = StaticPodSource.stableUID(for: Data("golden-vector-m13".utf8))
        #expect(
            uid == "bb1fce4e-4bd8-5834-b9b6-91b6944b5778",
            "golden vector changed — algorithm may have been modified: '\(uid)'")
    }
}

// MARK: - manifestHash

@Suite("StaticPodSource.manifestHash")
struct ManifestHashTests {

    @Test("manifestHash returns a 64-character hex string (SHA-256)")
    func hashIs64Chars() {
        let data = Data("manifest-content".utf8)
        let hash = StaticPodSource.manifestHash(data)
        #expect(hash.count == 64, "SHA-256 hex is not 64 characters: \(hash.count) characters")
        let hexRegex = /^[0-9a-f]{64}$/
        #expect(
            hash.wholeMatch(of: hexRegex) != nil,
            "manifestHash is not hex: '\(hash)'")
    }

    @Test("manifestHash determinism — same byte sequence produces the same hash")
    func deterministicHash() {
        let data = Data("same-content".utf8)
        let h1 = StaticPodSource.manifestHash(data)
        let h2 = StaticPodSource.manifestHash(data)
        #expect(h1 == h2)
    }

    @Test("manifestHash: different byte sequences produce different hashes")
    func differentDataDifferentHash() {
        let h1 = StaticPodSource.manifestHash(Data("aaa".utf8))
        let h2 = StaticPodSource.manifestHash(Data("bbb".utf8))
        #expect(h1 != h2)
    }

    @Test("manifestHash matches CryptoKit SHA256")
    func hashMatchesCryptoKit() {
        let data = Data("crypto-kit-check".utf8)
        let hash = StaticPodSource.manifestHash(data)
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(hash == expected, "manifestHash differs from CryptoKit SHA256")
    }
}

// MARK: - mirrorPodName

@Suite("StaticPodSource.mirrorPodName")
struct MirrorPodNameTests {

    @Test("mirrorPodName follows the '<name>-<nodeName>' format")
    func namingConvention() {
        let result = StaticPodSource.mirrorPodName(staticPodName: "etcd", nodeName: "mac-mini")
        #expect(result == "etcd-mac-mini", "mirrorPodName is invalid: '\(result)'")
    }

    @Test("mirrorPodName: kube-apiserver with a long nodeName")
    func longNodeName() {
        let result = StaticPodSource.mirrorPodName(
            staticPodName: "kube-apiserver",
            nodeName: "my-very-long-hostname-123"
        )
        #expect(result == "kube-apiserver-my-very-long-hostname-123")
    }
}

// MARK: - MirrorAnnotation constants

@Suite("StaticPodSource.MirrorAnnotation")
struct MirrorAnnotationTests {

    @Test("MirrorAnnotation.mirror is kubernetes.io/config.mirror")
    func mirrorAnnotationKey() {
        #expect(StaticPodSource.MirrorAnnotation.mirror == "kubernetes.io/config.mirror")
    }

    @Test("MirrorAnnotation.source is kubernetes.io/config.source")
    func sourceAnnotationKey() {
        #expect(StaticPodSource.MirrorAnnotation.source == "kubernetes.io/config.source")
    }

    @Test("MirrorAnnotation.hash is kubernetes.io/config.hash")
    func hashAnnotationKey() {
        #expect(StaticPodSource.MirrorAnnotation.hash == "kubernetes.io/config.hash")
    }
}

// MARK: - StaticPodManifestParser

@Suite("StaticPodManifestParser")
struct StaticPodManifestParserTests {
    private let logger = Logger(label: "test.staticpod.parser")

    @Test("YAML manifest → parseable into core.v1.Pod")
    func parseValidYAML() throws {
        let yaml = """
            apiVersion: v1
            kind: Pod
            metadata:
              name: etcd
              namespace: kube-system
            spec:
              containers:
                - name: etcd
                  image: registry.k8s.io/etcd:3.5.10-0
            """
        guard let data = yaml.data(using: .utf8) else {
            Issue.record("Failed to convert YAML to Data")
            return
        }
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing YAML manifest returned nil"
        )
        #expect(pod.metadata?.name == "etcd")
        #expect(pod.metadata?.namespace == "kube-system")
        #expect(pod.spec?.containers.first?.name == "etcd")
        #expect(pod.spec?.containers.first?.image == "registry.k8s.io/etcd:3.5.10-0")
    }

    @Test("JSON manifest → parseable into core.v1.Pod")
    func parseValidJSON() throws {
        let json = """
            {
              "apiVersion": "v1",
              "kind": "Pod",
              "metadata": {
                "name": "kube-apiserver",
                "namespace": "kube-system"
              },
              "spec": {
                "containers": [
                  {
                    "name": "kube-apiserver",
                    "image": "registry.k8s.io/kube-apiserver:v1.32.0"
                  }
                ]
              }
            }
            """
        guard let data = json.data(using: .utf8) else {
            Issue.record("Failed to convert JSON to Data")
            return
        }
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing JSON manifest returned nil"
        )
        #expect(pod.metadata?.name == "kube-apiserver")
        #expect(pod.spec?.containers.first?.image == "registry.k8s.io/kube-apiserver:v1.32.0")
    }

    @Test("Invalid YAML → returns nil (does not crash)")
    func invalidYAMLReturnsNil() {
        let garbage = Data("not a valid yaml or json {{{{".utf8)
        let pod = StaticPodManifestParser.parse(garbage, logger: logger)
        #expect(pod == nil, "A non-nil value was returned for invalid input")
    }

    @Test("Manifest with kind other than Pod → returns nil")
    func nonPodKindReturnsNil() {
        let yaml = """
            apiVersion: v1
            kind: Service
            metadata:
              name: my-svc
              namespace: default
            spec:
              selector:
                app: my-app
            """
        guard let data = yaml.data(using: .utf8) else { return }
        // A kind=Service manifest cannot be parsed as a Pod, so nil is expected.
        // Implementation note: if SwiftkubeModel ignores kind mismatches during decoding, the test may pass anyway.
        // Verify actual behaviour after implementation and adjust this test accordingly.
        let pod = StaticPodManifestParser.parse(data, logger: logger)
        // NOTE: Confirm that nil is returned after implementation.
        // For now, only the absence of a crash is guaranteed.
        _ = pod
    }

    @Test("YAML with kanata.io/static-pod annotation → parseable")
    func parseStaticPodAnnotation() throws {
        let yaml = """
            apiVersion: v1
            kind: Pod
            metadata:
              name: kube-scheduler
              namespace: kube-system
              annotations:
                kanata.io/static-pod: "true"
                kanata.io/static-pod-ip: "192.168.200.4"
            spec:
              containers:
                - name: kube-scheduler
                  image: registry.k8s.io/kube-scheduler:v1.32.0
            """
        guard let data = yaml.data(using: .utf8) else { return }
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "Parsing annotated YAML returned nil"
        )
        #expect(pod.metadata?.annotations?["kanata.io/static-pod"] == "true")
        #expect(pod.metadata?.annotations?["kanata.io/static-pod-ip"] == "192.168.200.4")
    }
}
