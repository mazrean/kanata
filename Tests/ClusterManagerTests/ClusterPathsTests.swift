// Tests/ClusterManagerTests/ClusterPathsTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("ClusterPaths")
struct ClusterPathsTests {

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

    @Test("contextName は kanata-<name> 形式")
    func contextName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.contextName == "kanata-dev")
    }

    @Test("kubeUserName は kanata-<name>-admin 形式")
    func kubeUserName() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.kubeUserName == "kanata-dev-admin")
    }

    @Test("stateDir は ~/.kanata/clusters/<name> 形式")
    func stateDir() throws {
        let paths = try ClusterPaths(name: "dev", home: "/home/user")
        #expect(paths.stateDir == "/home/user/.kanata/clusters/dev")
    }

    @Test("validate: 正常なクラスタ名は通過する")
    func validateValid() throws {
        try ClusterPaths.validate(name: "dev")
        try ClusterPaths.validate(name: "my-cluster")
        try ClusterPaths.validate(name: "a")
        try ClusterPaths.validate(name: "cluster123")
    }

    @Test("validate: 空文字はエラー")
    func validateEmpty() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "")
        }
    }

    @Test("validate: 先頭ハイフンはエラー")
    func validateLeadingHyphen() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "-dev")
        }
    }

    @Test("validate: 末尾ハイフンはエラー")
    func validateTrailingHyphen() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "dev-")
        }
    }

    @Test("validate: 大文字はエラー")
    func validateUppercase() throws {
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: "Dev")
        }
    }

    @Test("validate: 64 文字以上はエラー")
    func validateTooLong() throws {
        let longName = String(repeating: "a", count: 64)
        #expect(throws: ClusterNameError.self) {
            try ClusterPaths.validate(name: longName)
        }
    }

    @Test("validate: 63 文字は許可")
    func validateMaxLength() throws {
        let maxName = String(repeating: "a", count: 63)
        try ClusterPaths.validate(name: maxName)
    }
}
