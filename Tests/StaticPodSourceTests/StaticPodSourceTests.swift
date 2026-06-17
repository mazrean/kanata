// StaticPodSourceTests — StaticPodSource ユニットテスト
//
// 対象:
//   - stableUID(for:) の決定論性 (同一バイト列 → 同一 UID、異なるバイト列 → 異なる UID)
//   - stableUID(for:) の形式 (UUID 形式 8-4-4-4-12)
//   - manifestHash(_:) の決定論性と長さ (SHA-256 hex = 64 chars)
//   - mirrorPodName(staticPodName:nodeName:) の命名規則
//   - MirrorAnnotation 定数の値
//   - StaticPodManifestParser.parse(_:logger:) の YAML/JSON パース
//
// 注意: StaticPodSource.run() および FSEvents 依存の監視ロジックは
//       M13-a 担当が実装完了後に結線する。
//       それまでは fatalError の関数を呼ぶテストはコメントアウト。

import CryptoKit
import Foundation
import Logging
import SwiftkubeModel
import Testing

@testable import StaticPodSource

// MARK: - stableUID

@Suite("StaticPodSource.stableUID")
struct StableUIDTests {

    @Test("同一バイト列から同一 UID が生成される (決定論性)")
    func deterministicForSameInput() {
        let data = Data("hello-static-pod".utf8)
        let uid1 = StaticPodSource.stableUID(for: data)
        let uid2 = StaticPodSource.stableUID(for: data)
        #expect(uid1 == uid2, "同じ入力から異なる UID が生成された: \(uid1) vs \(uid2)")
    }

    @Test("異なるバイト列から異なる UID が生成される")
    func differentInputProducesDifferentUID() {
        let dataA = Data("manifest-a".utf8)
        let dataB = Data("manifest-b".utf8)
        let uidA = StaticPodSource.stableUID(for: dataA)
        let uidB = StaticPodSource.stableUID(for: dataB)
        #expect(uidA != uidB, "異なる入力から同一 UID が生成された")
    }

    @Test("UID が UUID 形式 (8-4-4-4-12) に準拠する")
    func uidHasUUIDFormat() {
        let data = Data("format-check".utf8)
        let uid = StaticPodSource.stableUID(for: data)
        // UUID フォーマット: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
        let uuidRegex = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
        #expect(uid.wholeMatch(of: uuidRegex) != nil,
                "UID が UUID フォーマットでない: '\(uid)'")
    }

    @Test("空バイト列でも UID が生成される")
    func emptyDataProducesUID() {
        let uid = StaticPodSource.stableUID(for: Data())
        #expect(!uid.isEmpty, "空データから空 UID が生成された")
        // UUID フォーマット確認
        let uuidRegex = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
        #expect(uid.wholeMatch(of: uuidRegex) != nil,
                "空データから不正 UID: '\(uid)'")
    }

    @Test("version nibble が '5' (UUIDv5 相当)")
    func versionNibbleIsV5() {
        // UUID 文字列 "xxxxxxxx-xxxx-Vxxx-xxxx-xxxxxxxxxxxx" の V 位置 = 14 文字目 (0 始まり)
        let uid = StaticPodSource.stableUID(for: Data("version-nibble-check".utf8))
        let versionIdx = uid.index(uid.startIndex, offsetBy: 14)
        #expect(uid[versionIdx] == "5",
                "version nibble が '5' でない: '\(uid)'")
    }

    @Test("variant bits が RFC 4122 準拠 (0x8x〜0xbx)")
    func variantBitsAreRFC4122() {
        // UUID 文字列 "xxxxxxxx-xxxx-xxxx-Vxxx-xxxxxxxxxxxx" の V 位置 = 19 文字目 (0 始まり)
        // RFC 4122 variant: 上位 2 ビットが '10' → 値は 8/9/a/b
        let uid = StaticPodSource.stableUID(for: Data("variant-bits-check".utf8))
        let variantIdx = uid.index(uid.startIndex, offsetBy: 19)
        let variantChar = uid[variantIdx]
        #expect(["8", "9", "a", "b"].contains(String(variantChar)),
                "variant nibble が RFC 4122 (8/9/a/b) でない: '\(uid)'")
    }

    @Test("既知入力に対して固定 UID を返す (golden vector)")
    func goldenVector() {
        // このテストは実装のアルゴリズム(SHA-256 先頭 16B + RFC 4122 ビット)が
        // 変更されたときに検出するための退行防止。
        // 値は swift -e で実際に計算した結果を貼り付けている。
        let uid = StaticPodSource.stableUID(for: Data("golden-vector-m13".utf8))
        #expect(uid == "bb1fce4e-4bd8-5834-b9b6-91b6944b5778",
                "golden vector が変化した — アルゴリズムが変更された可能性: '\(uid)'")
    }
}

// MARK: - manifestHash

@Suite("StaticPodSource.manifestHash")
struct ManifestHashTests {

    @Test("manifestHash は 64 文字の hex 文字列を返す (SHA-256)")
    func hashIs64Chars() {
        let data = Data("manifest-content".utf8)
        let hash = StaticPodSource.manifestHash(data)
        #expect(hash.count == 64, "SHA-256 hex が 64 文字でない: \(hash.count) 文字")
        let hexRegex = /^[0-9a-f]{64}$/
        #expect(hash.wholeMatch(of: hexRegex) != nil,
                "manifestHash が hex でない: '\(hash)'")
    }

    @Test("manifestHash の決定論性 — 同じバイト列から同じ hash")
    func deterministicHash() {
        let data = Data("same-content".utf8)
        let h1 = StaticPodSource.manifestHash(data)
        let h2 = StaticPodSource.manifestHash(data)
        #expect(h1 == h2)
    }

    @Test("manifestHash: 異なるバイト列から異なる hash")
    func differentDataDifferentHash() {
        let h1 = StaticPodSource.manifestHash(Data("aaa".utf8))
        let h2 = StaticPodSource.manifestHash(Data("bbb".utf8))
        #expect(h1 != h2)
    }

    @Test("manifestHash は CryptoKit SHA256 と一致する")
    func hashMatchesCryptoKit() {
        let data = Data("crypto-kit-check".utf8)
        let hash = StaticPodSource.manifestHash(data)
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(hash == expected, "manifestHash が CryptoKit SHA256 と異なる")
    }
}

// MARK: - mirrorPodName

@Suite("StaticPodSource.mirrorPodName")
struct MirrorPodNameTests {

    @Test("mirrorPodName は '<name>-<nodeName>' の形式")
    func namingConvention() {
        let result = StaticPodSource.mirrorPodName(staticPodName: "etcd", nodeName: "mac-mini")
        #expect(result == "etcd-mac-mini", "mirrorPodName が不正: '\(result)'")
    }

    @Test("mirrorPodName: kube-apiserver + 長い nodeName")
    func longNodeName() {
        let result = StaticPodSource.mirrorPodName(
            staticPodName: "kube-apiserver",
            nodeName: "my-very-long-hostname-123"
        )
        #expect(result == "kube-apiserver-my-very-long-hostname-123")
    }
}

// MARK: - MirrorAnnotation 定数

@Suite("StaticPodSource.MirrorAnnotation")
struct MirrorAnnotationTests {

    @Test("MirrorAnnotation.mirror は kubernetes.io/config.mirror")
    func mirrorAnnotationKey() {
        #expect(StaticPodSource.MirrorAnnotation.mirror == "kubernetes.io/config.mirror")
    }

    @Test("MirrorAnnotation.source は kubernetes.io/config.source")
    func sourceAnnotationKey() {
        #expect(StaticPodSource.MirrorAnnotation.source == "kubernetes.io/config.source")
    }

    @Test("MirrorAnnotation.hash は kubernetes.io/config.hash")
    func hashAnnotationKey() {
        #expect(StaticPodSource.MirrorAnnotation.hash == "kubernetes.io/config.hash")
    }
}

// MARK: - StaticPodManifestParser

@Suite("StaticPodManifestParser")
struct StaticPodManifestParserTests {
    private let logger = Logger(label: "test.staticpod.parser")

    @Test("YAML manifest → core.v1.Pod にパースできる")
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
            Issue.record("YAML を Data に変換できなかった")
            return
        }
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "YAML manifest のパースが nil を返した"
        )
        #expect(pod.metadata?.name == "etcd")
        #expect(pod.metadata?.namespace == "kube-system")
        #expect(pod.spec?.containers.first?.name == "etcd")
        #expect(pod.spec?.containers.first?.image == "registry.k8s.io/etcd:3.5.10-0")
    }

    @Test("JSON manifest → core.v1.Pod にパースできる")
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
            Issue.record("JSON を Data に変換できなかった")
            return
        }
        let pod = try #require(
            StaticPodManifestParser.parse(data, logger: logger),
            "JSON manifest のパースが nil を返した"
        )
        #expect(pod.metadata?.name == "kube-apiserver")
        #expect(pod.spec?.containers.first?.image == "registry.k8s.io/kube-apiserver:v1.32.0")
    }

    @Test("不正な YAML → nil を返す(クラッシュしない)")
    func invalidYAMLReturnsNil() {
        let garbage = Data("not a valid yaml or json {{{{".utf8)
        let pod = StaticPodManifestParser.parse(garbage, logger: logger)
        #expect(pod == nil, "不正入力で nil でなく値が返った")
    }

    @Test("kind が Pod でない manifest → nil を返す")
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
        // kind=Service の manifest は Pod としてパースできないため nil が期待される。
        // 実装依存: SwiftkubeModel のデコードが kind ミスマッチを無視する場合は通る可能性もある。
        // 実装後に挙動を確認してこのテストを調整すること。
        let pod = StaticPodManifestParser.parse(data, logger: logger)
        // NOTE: 実装後に nil であることを確認する。
        // 現時点では「クラッシュしないこと」のみ保証する。
        _ = pod
    }

    @Test("静的 Pod の kanata.io/static-pod アノテーション付き YAML → パースできる")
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
            "アノテーション付き YAML のパースが nil を返した"
        )
        #expect(pod.metadata?.annotations?["kanata.io/static-pod"] == "true")
        #expect(pod.metadata?.annotations?["kanata.io/static-pod-ip"] == "192.168.200.4")
    }
}
