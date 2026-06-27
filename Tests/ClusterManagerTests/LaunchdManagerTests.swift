// Tests/ClusterManagerTests/LaunchdManagerTests.swift

import Foundation
import Testing

@testable import ClusterManager

// MARK: - Helpers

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

@Suite("LaunchdManager plist generation")
struct LaunchdManagerTests {

    // MARK: - nodePlistContent

    @Test("nodePlistContent contains a Label")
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

    @Test("nodePlistContent contains run-node --cluster <name>")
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

    @Test("nodePlistContent contains WorkingDirectory")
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
        // stateDir is set as WorkingDirectory
        #expect(plist.contains("<string>/home/user/.kanata/clusters/dev</string>"))
    }

    @Test("nodePlistContent contains the HOME environment variable")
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

    @Test("nodePlistContent contains the kernel path")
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

    @Test("nodePlistContent Label is io.kanata.kanata.<name>")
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

    @Test("nodePlistContent ProgramArguments contains --probe-bin-dir and its value")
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

    @Test("nodePlistContent ProgramArguments contains --gw-image-dir and its value")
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

    // ExitTimeout must be large enough for graceful shutdown proportional to pod count (avoiding SIGKILL).
    @Test("nodePlistContent ExitTimeout is large enough (>= 300)")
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

    // Suppress immediate respawn after a vmnet leak: ThrottleInterval=30 makes launchd wait 30s before
    // respawning after a crash. The default of 10s can cause a crash-loop (re-create right after leak → 1001) (Bug3).
    @Test("nodePlistContent contains ThrottleInterval=30")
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
