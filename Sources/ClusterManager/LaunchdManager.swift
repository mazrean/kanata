// Sources/ClusterManager/LaunchdManager.swift
//
// クラスタ per-cluster plist の生成と launchd への登録・削除を担う。
// plist XML は文字列補間で構築し、bootstrap/bootout は Foundation.Process で
// launchctl を呼ぶ(Makefile の bootout-then-bootstrap 冪等パターンに準拠)。

import Foundation

/// クラスタ per-cluster plist の生成と launchd への登録・削除を行う。
public struct LaunchdManager: Sendable {

    // MARK: - Plist 生成

    /// netd plist の XML 文字列を生成して返す。
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — ラベル・サービス名・plist パスの導出元。
    ///   - descriptor: `ClusterDescriptor` — サブネット等のクラスタ固有値。
    ///   - netdBinaryPath: kanata-netd バイナリの絶対パス。
    ///   - kernelPath: Linux カーネルイメージの絶対パス (将来の拡張用; 現 netd は未使用)。
    ///   - natKernelPath: NAT カーネルイメージの絶対パス (同上)。
    ///   - artifactsDir: OCI イメージキャッシュディレクトリ (同上)。
    ///   - homeDir: ホームディレクトリ (環境変数 HOME に設定)。
    /// - Returns: plist XML 文字列。呼び出し元が `ClusterPaths.netdPlistPath` に書き出す。
    public static func netdPlistContent(
        paths: ClusterPaths,
        descriptor: ClusterDescriptor,
        netdBinaryPath: String,
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        homeDir: String
    ) -> String {
        let name = paths.name
        let label = paths.netdLabel               // "io.kanata.netd.<name>"
        let serviceName = paths.netdServiceName   // "io.kanata.netd.<name>"
        let subnet = descriptor.subnet

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(netdBinaryPath)</string>
                <string>--subnet</string>
                <string>\(subnet)</string>
                <string>--mask</string>
                <string>255.255.255.0</string>
                <string>--netd-service</string>
                <string>\(serviceName)</string>
            </array>
            <key>MachServices</key>
            <dict>
                <key>\(serviceName)</key>
                <true/>
            </dict>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>StandardOutPath</key>
            <string>/tmp/kanata-netd-\(name).log</string>
            <key>StandardErrorPath</key>
            <string>/tmp/kanata-netd-\(name).log</string>
        </dict>
        </plist>
        """
    }

    /// node (kanata run-node) plist の XML 文字列を生成して返す。
    ///
    /// `--pod-subnet` / `--kubelet-port` / `--run-dir` 等の per-cluster 値は
    /// `run-node` 起動時に `ClusterDescriptor` から直接ロードするため、
    /// ProgramArguments には含めない (ADR-0021 §D-1 注意参照)。
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — ラベル・stateDir の導出元。
    ///   - descriptor: `ClusterDescriptor` — クラスタ固有値 (WorkingDirectory に stateDir を使用)。
    ///   - kanataBinaryPath: kanata バイナリの絶対パス。
    ///   - shimBinaryPath: kanata-pod-shim バイナリの絶対パス。
    ///   - probeBinDir: kanata-probe バイナリを含むディレクトリの絶対パス。
    ///     `ProbePathResolver.resolve(...)` で導出した値を渡す。virtiofs 経由で VM 内に注入される。
    ///   - kernelPath: Linux カーネルイメージの絶対パス。
    ///   - natKernelPath: NAT カーネルイメージの絶対パス。
    ///   - artifactsDir: OCI イメージキャッシュディレクトリ。
    ///   - homeDir: ホームディレクトリ (環境変数 HOME に設定)。
    /// - Returns: plist XML 文字列。呼び出し元が `ClusterPaths.nodePlistPath` に書き出す。
    /// run-node の pod-host モード既定値。
    /// ADR-0022 (M23 Stage C): in-process pod-host を既定にする。run-node が vmnet network を
    /// 1 つ所有し全 pod VM をプロセス内で起動する (予約 1/クラスタ、netd 不要)。
    /// レガシー (shim spawn + netd) に戻す場合は CreateCluster 側で `podHostMode: "off"` を渡す。
    public static let defaultPodHostMode: String = "on"

    /// node (run-node) が SIGTERM 受信から全 pod VM stop + vmnet network 解放までに使える猶予秒数。
    /// pod-host 統合により 1 プロセスが多数の pod VM を抱えるため、graceful 停止時間が
    /// pod 数に比例して伸びる。SIGKILL に格上げされると vmnet がリークし reboot が必要になるため、
    /// pod 数を見込んだ十分大きい固定値を取る (ADR-0022 §vmnet ライフサイクルと安全性)。
    public static let nodeExitTimeoutSeconds: Int = 300

    public static func nodePlistContent(
        paths: ClusterPaths,
        descriptor: ClusterDescriptor,
        kanataBinaryPath: String,
        shimBinaryPath: String,
        probeBinDir: String,
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        homeDir: String,
        // ADR-0022: in-process pod-host を既定。"off" でレガシー (shim+netd) に戻せる逃げ道。
        podHostMode: String = LaunchdManager.defaultPodHostMode
    ) -> String {
        let name = paths.name
        let label = paths.nodeLabel   // "io.kanata.kanata.<name>"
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
                <string>--shim-binary</string>
                <string>\(shimBinaryPath)</string>
                <string>--probe-bin-dir</string>
                <string>\(probeBinDir)</string>
                <string>--artifacts-dir</string>
                <string>\(artifactsDir)</string>
                <string>--pod-host-mode</string>
                <string>\(podHostMode)</string>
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

    // MARK: - launchd 操作

    /// netd を bootstrap する。事前に bootout を試みることで冪等性を確保する。
    ///
    /// `launchctl bootout gui/<uid> <plist>` (失敗を無視) の後
    /// `launchctl bootstrap gui/<uid> <plist>` を実行する。
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — `netdPlistPath` の導出元。
    ///   - userID: 対象ユーザーの UID。
    /// - Throws: `launchctl bootstrap` が非ゼロ終了した場合 `LaunchdError`。
    public static func bootstrapNetd(paths: ClusterPaths, userID: uid_t) throws {
        let domain = "gui/\(userID)"
        try launchctlBootout(domain: domain, plistPath: paths.netdPlistPath)
        try launchctlBootstrap(domain: domain, plistPath: paths.netdPlistPath)
    }

    /// node を bootstrap する。事前に bootout を試みることで冪等性を確保する。
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — `nodePlistPath` の導出元。
    ///   - userID: 対象ユーザーの UID。
    /// - Throws: `launchctl bootstrap` が非ゼロ終了した場合 `LaunchdError`。
    public static func bootstrapNode(paths: ClusterPaths, userID: uid_t) throws {
        let domain = "gui/\(userID)"
        try launchctlBootout(domain: domain, plistPath: paths.nodePlistPath)
        try launchctlBootstrap(domain: domain, plistPath: paths.nodePlistPath)
    }

    /// netd を bootout する。未登録の場合は何もしない。
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — `netdPlistPath` の導出元。
    ///   - userID: 対象ユーザーの UID。
    /// - Throws: `launchctl bootout` が plist 未登録以外の理由で失敗した場合 `LaunchdError`。
    public static func bootoutNetd(paths: ClusterPaths, userID: uid_t) throws {
        try launchctlBootout(domain: "gui/\(userID)", plistPath: paths.netdPlistPath)
    }

    /// node を bootout する。未登録の場合は何もしない。
    ///
    /// - Parameters:
    ///   - paths: `ClusterPaths` — `nodePlistPath` の導出元。
    ///   - userID: 対象ユーザーの UID。
    /// - Throws: `launchctl bootout` が plist 未登録以外の理由で失敗した場合 `LaunchdError`。
    public static func bootoutNode(paths: ClusterPaths, userID: uid_t) throws {
        try launchctlBootout(domain: "gui/\(userID)", plistPath: paths.nodePlistPath)
    }

    // MARK: - Private helpers

    /// `launchctl bootstrap <domain> <plistPath>` を実行する。
    /// 非ゼロ終了コードを `LaunchdError` として throw する。
    private static func launchctlBootstrap(domain: String, plistPath: String) throws {
        // stdout/stderr は親プロセスに引き継ぐ(デバッグしやすさ優先)
        try runLaunchctl(arguments: ["bootstrap", domain, plistPath])
    }

    /// `launchctl bootout <domain> <plistPath>` を実行する。
    /// 未登録などで非ゼロ終了しても無視する(冪等 bootout のため)。
    private static func launchctlBootout(domain: String, plistPath: String) throws {
        // bootout は未登録なら非ゼロを返すが、それは正常。無視して続行する。
        // 出力も抑制する(未登録時の "Boot-out failed" メッセージをコンソールに漏らさない)。
        try? runLaunchctl(arguments: ["bootout", domain, plistPath], suppressOutput: true)
    }

    /// Foundation.Process で `/bin/launchctl <arguments>` を実行する。
    /// 非ゼロ終了コードを `LaunchdError.nonZeroExit` として throw する。
    ///
    /// - Parameters:
    ///   - arguments: launchctl に渡す引数。
    ///   - suppressOutput: `true` のとき stdout/stderr を `/dev/null` へリダイレクトする。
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

/// `LaunchdManager` が throw するエラー。
public enum LaunchdError: Error, CustomStringConvertible {
    /// `launchctl` が非ゼロ終了コードを返した。
    case nonZeroExit(command: String, exitCode: Int32)

    public var description: String {
        switch self {
        case let .nonZeroExit(command, exitCode):
            return "launchctl command exited with code \(exitCode): \(command)"
        }
    }
}
