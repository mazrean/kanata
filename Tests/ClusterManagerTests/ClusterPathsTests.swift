// Tests/ClusterManagerTests/ClusterPathsTests.swift

import Foundation
import Testing

@testable import ClusterManager

@Suite("ClusterPaths")
struct ClusterPathsTests {

    // MARK: - validate: Happy path

    @Test("validate: minimum cluster name (1 character) passes")
    func validateSingleChar() throws {
        try ClusterPaths.validate(name: "a")
    }

    @Test("validate: name with hyphens passes")
    func validateWithHyphen() throws {
        try ClusterPaths.validate(name: "my-cluster-1")
    }

    @Test("validate: dev passes")
    func validateDev() throws {
        try ClusterPaths.validate(name: "dev")
    }

    @Test("validate: 63 characters passes")
    func validateMaxLength() throws {
        let maxName = String(repeating: "a", count: 63)
        try ClusterPaths.validate(name: maxName)
    }

    // MARK: - validate: Error cases

    @Test("validate: empty string is an error")
    func validateEmpty() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "")
        }
    }

    @Test("validate: 64 or more characters is an error")
    func validateTooLong() throws {
        let longName = String(repeating: "a", count: 64)
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: longName)
        }
    }

    @Test("validate: leading hyphen is an error")
    func validateLeadingHyphen() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "-x")
        }
    }

    @Test("validate: trailing hyphen is an error")
    func validateTrailingHyphen() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "x-")
        }
    }

    @Test("validate: uppercase letters are an error")
    func validateUppercase() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "Dev")
        }
    }

    @Test("validate: underscore is an error")
    func validateUnderscore() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "a_b")
        }
    }

    @Test("validate: dot is an error")
    func validateDot() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "a.b")
        }
    }

    // MARK: - Derived properties

    @Test("nodeLabel has the format io.kanata.kanata.<name>")
    func nodeLabel() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.nodeLabel == "io.kanata.kanata.dev")
    }

    @Test("stateDir has the format ~/.kanata/clusters/<name>")
    func stateDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.stateDir == "/home/user/.kanata/clusters/dev")
    }

    @Test("runDir is stateDir/run")
    func runDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.runDir == "/home/user/.kanata/clusters/dev/run")
    }

    @Test("pkiDir is stateDir/pki")
    func pkiDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.pkiDir == "/home/user/.kanata/clusters/dev/pki")
    }

    @Test("staticPodsDir is stateDir/static-pods")
    func staticPodsDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.staticPodsDir == "/home/user/.kanata/clusters/dev/static-pods")
    }

    @Test("coreDNSConfigDir is runDir/coredns")
    func coreDNSConfigDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.coreDNSConfigDir == "/home/user/.kanata/clusters/dev/run/coredns")
    }

    @Test("adminKubeconfigPath is stateDir/admin.kubeconfig")
    func adminKubeconfigPath() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.adminKubeconfigPath == "/home/user/.kanata/clusters/dev/admin.kubeconfig")
    }

    @Test("clusterMetadataPath is stateDir/cluster.json")
    func clusterMetadataPath() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.clusterMetadataPath == "/home/user/.kanata/clusters/dev/cluster.json")
    }

    @Test("nodePlistPath is stateDir/io.kanata.kanata.<name>.plist")
    func nodePlistPath() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.nodePlistPath == "/home/user/.kanata/clusters/dev/io.kanata.kanata.dev.plist")
    }

    @Test("contextName has the format kanata-<name>")
    func contextName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.contextName == "kanata-dev")
    }

    @Test("kubeClusterName has the format kanata-<name>")
    func kubeClusterName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.kubeClusterName == "kanata-dev")
    }

    @Test("kubeUserName has the format kanata-<name>-admin")
    func kubeUserName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.kubeUserName == "kanata-dev-admin")
    }

    // MARK: - Storage paths

    @Test("storageDir is stateDir/storage")
    func storageDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.storageDir == "/home/user/.kanata/clusters/dev/storage")
    }

    @Test("etcdDataDir is storageDir/etcd-data")
    func etcdDataDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.etcdDataDir == "/home/user/.kanata/clusters/dev/storage/etcd-data")
    }

    @Test("dynamicPVDir returns storageDir/pv/<pvName>")
    func dynamicPVDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.dynamicPVDir(pvName: "pvc-abc123") == "/home/user/.kanata/clusters/dev/storage/pv/pvc-abc123")
    }

    @Test("dynamicPVDir with multi-cluster name produces correct path")
    func dynamicPVDirMultiCluster() throws {
        let paths = try ClusterPaths(name: "staging", home: "/home/user")
        #expect(paths.dynamicPVDir(pvName: "pvc-xyz789") == "/home/user/.kanata/clusters/staging/storage/pv/pvc-xyz789")
    }
}
