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
        netdServiceName: paths.netdServiceName,
        netdLabel: paths.netdLabel,
        nodeLabel: paths.nodeLabel,
        stateDir: paths.stateDir,
        createdAt: Date(timeIntervalSince1970: 0),
        status: .creating
    )
}

@Suite("LaunchdManager plist 生成")
struct LaunchdManagerTests {

    // MARK: - netdPlistContent

    @Test("netdPlistContent に Label が含まれる")
    func netdPlistLabel() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.netdPlistContent(
            paths: paths,
            descriptor: descriptor,
            netdBinaryPath: "/usr/local/bin/kanata-netd",
            kernelPath: "/usr/local/share/kanata/vmlinux",
            natKernelPath: "/usr/local/share/kanata/vmlinux-nat",
            artifactsDir: "/usr/local/var/kanata/artifacts",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>io.kanata.netd.dev</string>"))
    }

    @Test("netdPlistContent の Label キーは io.kanata.netd.<name>")
    func netdPlistLabelKey() throws {
        let paths = try makePaths(name: "staging")
        let descriptor = try makeDescriptor(name: "staging")
        let plist = LaunchdManager.netdPlistContent(
            paths: paths,
            descriptor: descriptor,
            netdBinaryPath: "/usr/local/bin/kanata-netd",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/artifacts",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>io.kanata.netd.staging</string>"))
    }

    @Test("netdPlistContent に MachServices が含まれる")
    func netdPlistMachServices() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.netdPlistContent(
            paths: paths,
            descriptor: descriptor,
            netdBinaryPath: "/usr/local/bin/kanata-netd",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<key>MachServices</key>"))
        // サービス名は netdLabel と同一
        #expect(plist.contains("io.kanata.netd.dev"))
    }

    @Test("netdPlistContent に --netd-service フラグが含まれる")
    func netdPlistNetdServiceArg() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.netdPlistContent(
            paths: paths,
            descriptor: descriptor,
            netdBinaryPath: "/usr/local/bin/kanata-netd",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>--netd-service</string>"))
    }

    @Test("netdPlistContent にバイナリパスが含まれる")
    func netdPlistBinaryPath() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.netdPlistContent(
            paths: paths,
            descriptor: descriptor,
            netdBinaryPath: "/usr/local/bin/kanata-netd",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>/usr/local/bin/kanata-netd</string>"))
    }

    // MARK: - nodePlistContent

    @Test("nodePlistContent に Label が含まれる")
    func nodePlistLabel() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/usr/local/share/kanata/vmlinux",
            natKernelPath: "/usr/local/share/kanata/vmlinux-nat",
            artifactsDir: "/usr/local/var/kanata/artifacts",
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/usr/local/share/kanata/vmlinux",
            natKernelPath: "/usr/local/share/kanata/vmlinux-nat",
            artifactsDir: "/a",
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>--probe-bin-dir</string>"))
        #expect(plist.contains("<string>/usr/local/share/kanata/probe</string>"))
    }

    // ADR-0022 (M23 Stage C): in-process pod-host を既定にする。
    @Test("nodePlistContent は既定で --pod-host-mode on を含む")
    func nodePlistPodHostModeDefault() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<string>--pod-host-mode</string>"))
        #expect(plist.contains("<string>on</string>"))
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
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
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            homeDir: "/home/user"
        )
        #expect(plist.contains("<key>ThrottleInterval</key>"))
        #expect(plist.contains("<integer>30</integer>"))
    }

    // レガシー逃げ道: pod-host-mode=off を明示できる。
    @Test("nodePlistContent は podHostMode=off を反映する")
    func nodePlistPodHostModeOff() throws {
        let paths = try makePaths()
        let descriptor = try makeDescriptor()
        let plist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: "/usr/local/bin/kanata",
            shimBinaryPath: "/usr/local/bin/kanata-pod-shim",
            probeBinDir: "/usr/local/share/kanata/probe",
            kernelPath: "/k",
            natKernelPath: "/knat",
            artifactsDir: "/a",
            homeDir: "/home/user",
            podHostMode: "off"
        )
        #expect(plist.contains("<string>--pod-host-mode</string>"))
        #expect(plist.contains("<string>off</string>"))
    }
}
