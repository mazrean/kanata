// Sources/ClusterManager/LaunchdManager.swift
//
// Generates per-cluster plist files and handles launchd registration and removal.
// plist XML is built via string interpolation; bootstrap/bootout invoke launchctl
// via Foundation.Process (following the idempotent bootout-then-bootstrap pattern from the Makefile).

import Foundation

/// Generates per-cluster plist files and handles launchd registration and removal.
public struct LaunchdManager: Sendable {

    // MARK: - Plist generation

    /// Generates and returns the plist XML string for a node (kanata run-node).
    ///
    /// Per-cluster values such as `--pod-subnet` / `--kubelet-port` / `--run-dir` are loaded
    /// directly from `ClusterDescriptor` at run-node startup and are therefore not included in
    /// ProgramArguments (see ADR-0021 §D-1 note).
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — source for label and stateDir derivation.
    ///   - descriptor: `ClusterDescriptor` — cluster-specific values (stateDir used as WorkingDirectory).
    ///   - kanataBinaryPath: Absolute path to the kanata binary.
    ///   - probeBinDir: Absolute path to the directory containing the kanata-probe binary.
    ///     Pass the value derived by `ProbePathResolver.resolve(...)`. Injected into the VM via virtiofs.
    ///   - kernelPath: Absolute path to the Linux kernel image.
    ///   - natKernelPath: Absolute path to the NAT kernel image.
    ///   - artifactsDir: Writable directory where OCI image cache / rootfs are written.
    ///   - gwImageDir: Absolute path to the gw-image OCI Layout directory.
    ///     Pass the value derived by `GwImagePathResolver.resolve(...)`. An empty string lets run-node auto-detect at startup.
    ///   - homeDir: Home directory (set as the HOME environment variable).
    /// - Returns: plist XML string. The caller writes it to `ClusterPaths.nodePlistPath`.

    /// Grace period in seconds available to a node (run-node) between receiving SIGTERM
    /// and completing all pod VM stops and vmnet network release.
    /// Because pod-host consolidation means one process hosts many pod VMs, graceful
    /// shutdown time grows proportionally to pod count. Upgrading to SIGKILL leaks vmnet
    /// and requires a reboot, so a sufficiently large fixed value is used to accommodate
    /// the expected pod count (ADR-0022 §vmnet lifecycle and safety).
    public static let nodeExitTimeoutSeconds: Int = 300

    public static func nodePlistContent(
        paths: ClusterPaths,
        descriptor: ClusterDescriptor,
        kanataBinaryPath: String,
        probeBinDir: String,
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        gwImageDir: String,
        homeDir: String
    ) -> String {
        let name = paths.name
        let label = paths.nodeLabel  // "io.kanata.kanata.<name>"
        let stateDir = paths.stateDir

        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>\(label)</string>
                <key>ProgramArguments</key>
                <array>
                    <string>\(kanataBinaryPath)</string>
                    <string>run-node</string>
                    <string>--cluster</string>
                    <string>\(name)</string>
                    <string>--kernel-path</string>
                    <string>\(kernelPath)</string>
                    <string>--nat-kernel-path</string>
                    <string>\(natKernelPath)</string>
                    <string>--probe-bin-dir</string>
                    <string>\(probeBinDir)</string>
                    <string>--artifacts-dir</string>
                    <string>\(artifactsDir)</string>
                    <string>--gw-image-dir</string>
                    <string>\(gwImageDir)</string>
                </array>
                <key>RunAtLoad</key>
                <true/>
                <key>KeepAlive</key>
                <true/>
                <key>StandardOutPath</key>
                <string>/tmp/kanata-\(name).log</string>
                <key>StandardErrorPath</key>
                <string>/tmp/kanata-\(name).log</string>
                <key>WorkingDirectory</key>
                <string>\(stateDir)</string>
                <key>EnvironmentVariables</key>
                <dict>
                    <key>HOME</key>
                    <string>\(homeDir)</string>
                </dict>
                <key>ExitTimeout</key>
                <integer>\(LaunchdManager.nodeExitTimeoutSeconds)</integer>
                <key>ThrottleInterval</key>
                <integer>30</integer>
            </dict>
            </plist>
            """
    }

    // MARK: - launchd operations

    /// Bootstraps the node. Attempts a bootout first to ensure idempotency.
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — source for `nodePlistPath` derivation.
    ///   - userID: UID of the target user.
    /// - Throws: `LaunchdError` if `launchctl bootstrap` exits with a non-zero code.
    public static func bootstrapNode(paths: ClusterPaths, userID: uid_t) throws {
        let domain = "gui/\(userID)"
        try launchctlBootout(domain: domain, plistPath: paths.nodePlistPath)
        try installLaunchAgentSymlink(plistPath: paths.nodePlistPath)
        try launchctlBootstrap(domain: domain, plistPath: paths.nodePlistPath)
    }

    /// Boots out the node. Does nothing if the node is not registered.
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — source for `nodePlistPath` derivation.
    ///   - userID: UID of the target user.
    /// - Throws: `LaunchdError` if `launchctl bootout` fails for a reason other than the plist not being registered.
    public static func bootoutNode(paths: ClusterPaths, userID: uid_t) throws {
        try launchctlBootout(domain: "gui/\(userID)", plistPath: paths.nodePlistPath)
        removeLaunchAgentSymlink(plistPath: paths.nodePlistPath)
    }

    // MARK: - LaunchAgents symlink

    /// ~/Library/LaunchAgents/ path for the plist symlink.
    /// launchd loads plist files from this directory at login, so placing a symlink here
    /// ensures the cluster node survives macOS reboots without manual re-bootstrap.
    private static func launchAgentSymlinkPath(plistPath: String) -> String {
        let filename = (plistPath as NSString).lastPathComponent
        let launchAgentsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents").path
        return "\(launchAgentsDir)/\(filename)"
    }

    private static func installLaunchAgentSymlink(plistPath: String) throws {
        let fm = FileManager.default
        let link = launchAgentSymlinkPath(plistPath: plistPath)
        let dir = (link as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? fm.removeItem(atPath: link)
        try fm.createSymbolicLink(atPath: link, withDestinationPath: plistPath)
    }

    private static func removeLaunchAgentSymlink(plistPath: String) {
        let link = launchAgentSymlinkPath(plistPath: plistPath)
        try? FileManager.default.removeItem(atPath: link)
    }

    // MARK: - Private helpers

    /// Runs `launchctl bootstrap <domain> <plistPath>`.
    /// Throws `LaunchdError` on a non-zero exit code.
    private static func launchctlBootstrap(domain: String, plistPath: String) throws {
        // Inherit stdout/stderr from the parent process (to aid debugging)
        try runLaunchctl(arguments: ["bootstrap", domain, plistPath])
    }

    /// Runs `launchctl bootout <domain> <plistPath>`.
    /// Non-zero exit due to the job not being registered is silently ignored (for idempotent bootout).
    private static func launchctlBootout(domain: String, plistPath: String) throws {
        // bootout returns non-zero when the job is not registered, which is normal; ignore and continue.
        // Output is also suppressed (to avoid leaking "Boot-out failed" messages when not registered).
        try? runLaunchctl(arguments: ["bootout", domain, plistPath], suppressOutput: true)
    }

    /// Runs `/bin/launchctl <arguments>` via Foundation.Process.
    /// Throws `LaunchdError.nonZeroExit` on a non-zero exit code.
    ///
    /// - Parameters:
    ///   - arguments: Arguments passed to launchctl.
    ///   - suppressOutput: When `true`, redirects stdout/stderr to `/dev/null`.
    private static func runLaunchctl(arguments: [String], suppressOutput: Bool = false) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = arguments
        if suppressOutput {
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
        }
        try proc.run()
        proc.waitUntilExit()

        let status = proc.terminationStatus
        guard status == 0 else {
            throw LaunchdError.nonZeroExit(
                command: (["/bin/launchctl"] + arguments).joined(separator: " "),
                exitCode: status
            )
        }
    }
}

// MARK: - Error

/// Errors thrown by `LaunchdManager`.
public enum LaunchdError: Error, CustomStringConvertible {
    /// `launchctl` returned a non-zero exit code.
    case nonZeroExit(command: String, exitCode: Int32)

    public var description: String {
        switch self {
        case .nonZeroExit(let command, let exitCode):
            return "launchctl command exited with code \(exitCode): \(command)"
        }
    }
}
