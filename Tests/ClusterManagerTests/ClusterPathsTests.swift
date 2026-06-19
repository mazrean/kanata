// Tests/ClusterManagerTests/ClusterPathsTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("ClusterPaths")
struct ClusterPathsTests {

    // MARK: - validate: 正常系

    @Test("validate: 最小クラスタ名 (1 文字) は通過する")
    func validateSingleChar() throws {
        try ClusterPaths.validate(name: "a")
    }

    @Test("validate: ハイフン含みの名前は通過する")
    func validateWithHyphen() throws {
        try ClusterPaths.validate(name: "my-cluster-1")
    }

    @Test("validate: dev は通過する")
    func validateDev() throws {
        try ClusterPaths.validate(name: "dev")
    }

    @Test("validate: 63 文字は通過する")
    func validateMaxLength() throws {
        let maxName = String(repeating: "a", count: 63)
        try ClusterPaths.validate(name: maxName)
    }

    // MARK: - validate: 異常系

    @Test("validate: 空文字はエラー")
    func validateEmpty() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "")
        }
    }

    @Test("validate: 64 文字以上はエラー")
    func validateTooLong() throws {
        let longName = String(repeating: "a", count: 64)
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: longName)
        }
    }

    @Test("validate: 先頭ハイフンはエラー")
    func validateLeadingHyphen() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "-x")
        }
    }

    @Test("validate: 末尾ハイフンはエラー")
    func validateTrailingHyphen() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "x-")
        }
    }

    @Test("validate: 大文字はエラー")
    func validateUppercase() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "Dev")
        }
    }

    @Test("validate: アンダースコアはエラー")
    func validateUnderscore() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "a_b")
        }
    }

    @Test("validate: ドットはエラー")
    func validateDot() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "a.b")
        }
    }

    // MARK: - 導出プロパティ

    @Test("netdLabel は io.kanata.netd.<name> 形式")
    func netdLabel() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.netdLabel == "io.kanata.netd.dev")
    }

    @Test("nodeLabel は io.kanata.kanata.<name> 形式")
    func nodeLabel() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.nodeLabel == "io.kanata.kanata.dev")
    }

    @Test("netdServiceName は io.kanata.netd.<name> 形式")
    func netdServiceName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.netdServiceName == "io.kanata.netd.dev")
    }

    @Test("stateDir は ~/.kanata/clusters/<name> 形式")
    func stateDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.stateDir == "/home/user/.kanata/clusters/dev")
    }

    @Test("runDir は stateDir/run")
    func runDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.runDir == "/home/user/.kanata/clusters/dev/run")
    }

    @Test("pkiDir は stateDir/pki")
    func pkiDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.pkiDir == "/home/user/.kanata/clusters/dev/pki")
    }

    @Test("staticPodsDir は stateDir/static-pods")
    func staticPodsDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.staticPodsDir == "/home/user/.kanata/clusters/dev/static-pods")
    }

    @Test("coreDNSConfigDir は runDir/coredns")
    func coreDNSConfigDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.coreDNSConfigDir == "/home/user/.kanata/clusters/dev/run/coredns")
    }

    @Test("adminKubeconfigPath は stateDir/admin.kubeconfig")
    func adminKubeconfigPath() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.adminKubeconfigPath == "/home/user/.kanata/clusters/dev/admin.kubeconfig")
    }

    @Test("clusterMetadataPath は stateDir/cluster.json")
    func clusterMetadataPath() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.clusterMetadataPath == "/home/user/.kanata/clusters/dev/cluster.json")
    }

    @Test("netdPlistPath は stateDir/io.kanata.netd.<name>.plist")
    func netdPlistPath() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.netdPlistPath == "/home/user/.kanata/clusters/dev/io.kanata.netd.dev.plist")
    }

    @Test("nodePlistPath は stateDir/io.kanata.kanata.<name>.plist")
    func nodePlistPath() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.nodePlistPath == "/home/user/.kanata/clusters/dev/io.kanata.kanata.dev.plist")
    }

    @Test("contextName は kanata-<name> 形式")
    func contextName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.contextName == "kanata-dev")
    }

    @Test("kubeClusterName は kanata-<name> 形式")
    func kubeClusterName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.kubeClusterName == "kanata-dev")
    }

    @Test("kubeUserName は kanata-<name>-admin 形式")
    func kubeUserName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.kubeUserName == "kanata-dev-admin")
    }
}
