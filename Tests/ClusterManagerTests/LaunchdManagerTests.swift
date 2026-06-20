// Tests/ClusterManagerTests/LaunchdManagerTests.swift

import Testing
import Foundation
@testable import ClusterManager

// MARK: - ヘルパー

private func makePaths(name: String = "dev") throws -> ClusterPaths {
    try ClusterPaths(name: name, home: "/home/user")
}

private func makeDescriptor(name: String = "dev", subnet: String = "192.168.100.0") throws -> ClusterDescriptor {
    let paths = try makePaths(name: name)
    return ClusterDescriptor(
        name: name,
        subnet: subnet,
        kubeletPort: 10250,
        contextName: paths.contextName,
        nodeLabel: paths.nodeLabel,
        stateDir: paths.stateDir,
        createdAt: Date(timeIntervalSince1970: 0),
        status: .creating
    )
}

@Suite("LaunchdManager plist 生成")
struct LaunchdManagerTests {

    // MARK: - nodePlistContent

    @Test("nodePlistContent に Label が含まれる")
    func nodePlistLabel() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/usr/local/share/kanata/vmlinux",
            natKernelPath: "/usr/local/share/kanata/vmlinux-nat",
            artifactsDir: "/usr/local/var/kanata/artifacts",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>io.kanata.kanata.dev</string>"))
    }

    @Test("nodePlistContent に run-node --cluster <name> が含まれる")
    func nodePlistRunNodeCluster() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>run-node</string>"))
        #expect(plist.contains("<string>--cluster</string>"))
        #expect(plist.contains("<string>dev</string>"))
    }

    @Test("nodePlistContent に WorkingDirectory が含まれる")
    func nodePlistWorkingDirectory() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<key>WorkingDirectory</key>"))
        // stateDir が WorkingDirectory に設定される
        #expect(plist.contains("<string>/home/user/.kanata/clusters/dev</string>"))
    }

    @Test("nodePlistContent に HOME 環境変数が含まれる")
    func nodePlistHomeEnv() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<key>HOME</key>"))
        #expect(plist.contains("<string>/home/user</string>"))
    }

    @Test("nodePlistContent にカーネルパスが含まれる")
    func nodePlistKernelPath() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/usr/local/share/kanata/vmlinux",
            natKernelPath: "/usr/local/share/kanata/vmlinux-nat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>--kernel-path</string>"))
        #expect(plist.contains("<string>/usr/local/share/kanata/vmlinux</string>"))
    }

    @Test("nodePlistContent の Label は io.kanata.kanata.<name>")
    func nodePlistLabelFormat() throws {
        let paths = try makePaths(name: "my-cluster-1")
        let descriptor = try makeDescriptor(name: "my-cluster-1")
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>io.kanata.kanata.my-cluster-1</string>"))
    }

    @Test("nodePlistContent の ProgramArguments に --probe-bin-dir とその値が含まれる")
    func nodePlistProbeBinDir() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>--probe-bin-dir</string>"))
        #expect(plist.contains("<string>/usr/local/share/kanata/probe</string>"))
    }

    @Test("nodePlistContent の ProgramArguments に --gw-image-dir とその値が含まれる")
    func nodePlistGwImageDir() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>--gw-image-dir</string>"))
        #expect(plist.contains("<string>/usr/local/share/kanata/gw-image</string>"))
    }

    // pod 数に比例した graceful 停止のため ExitTimeout を十分大きく取る (SIGKILL 回避)。
    @Test("nodePlistContent の ExitTimeout は十分大きい (>= 300)")
    func nodePlistExitTimeout() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<integer>300</integer>"))
    }

    // vmnet leak 後の即 respawn 抑制: ThrottleInterval=30 で crash 後 30s 待ってから respawn。
    // launchd デフォルト 10s では leak 直後に再 create → 1001 crash-loop になりうる (Bug3)。
    @Test("nodePlistContent に ThrottleInterval=30 が含まれる")
    func nodePlistThrottleInterval() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            gwImageDir: "/usr/local/share/kanata/gw-image",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<key>ThrottleInterval</key>"))
        #expect(plist.contains("<integer>30</integer>"))
    }

}
