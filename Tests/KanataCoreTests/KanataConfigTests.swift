import Foundation
import Testing

@testable import KanataCore

@Suite("KanataConfig")
struct KanataConfigTests {

    @Test("explicit values are preserved")
    func explicitValues() {
        let cfg = KanataConfig(
            nodeName: "test-node",
            kubeconfigPath: "/tmp/kubeconfig",
            kubeletPort: 10251,
            reservedCPUs: 2,
            reservedMemoryBytes: 536_870_912
        )
        #expect(cfg.nodeName == "test-node")
        #expect(cfg.kubeconfigPath == "/tmp/kubeconfig")
        #expect(cfg.kubeletPort == 10251)
        #expect(cfg.reservedCPUs == 2)
        #expect(cfg.reservedMemoryBytes == 536_870_912)
    }

    @Test("withDefaults fills in port and resources")
    func defaults() {
        let cfg = KanataConfig.withDefaults(
            nodeName: "my-node",
            kubeconfigPath: "/tmp/kc"
        )
        #expect(cfg.nodeName == "my-node")
        #expect(cfg.kubeconfigPath == "/tmp/kc")
        #expect(cfg.kubeletPort == 10250)
        #expect(cfg.reservedCPUs == 0)
        #expect(cfg.reservedMemoryBytes == 0)
    }

    @Test("withDefaults uses hostname when nodeName is nil")
    func defaultNodeName() {
        let cfg = KanataConfig.withDefaults()
        #expect(!cfg.nodeName.isEmpty)
    }

    @Test("withDefaults uses ~/.kube/config when kubeconfigPath is nil")
    func defaultKubeconfigPath() {
        let cfg = KanataConfig.withDefaults()
        #expect(cfg.kubeconfigPath.hasSuffix(".kube/config"))
    }
}
