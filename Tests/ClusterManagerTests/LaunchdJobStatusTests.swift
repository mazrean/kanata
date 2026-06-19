// Tests/ClusterManagerTests/LaunchdJobStatusTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("LaunchdJobStatus.parse")
struct LaunchdJobStatusTests {

    // MARK: - 稼働中サンプル

    @Test("pid 行ありなら isRunning=true")
    func runningJobIsRunning() {
        let output = """
        gui/501/io.kanata.kanata.dev = {
            active count = 1
            path = /Users/user/Library/LaunchAgents/io.kanata.kanata.dev.plist
            type = LaunchAgent
            state = running

            runs = 1
            pid = 12345
            last exit code = (never exited)
        }
        """
        let status = LaunchdJobStatus.parse(output)
        #expect(status.isRunning == true)
        #expect(status.pid == 12345)
    }

    @Test("稼働中ジョブで last exit code = (never exited) → lastExitCode=nil")
    func runningJobNeverExited() {
        let output = """
        gui/501/io.kanata.kanata.dev = {
            runs = 1
            pid = 12345
            last exit code = (never exited)
        }
        """
        let status = LaunchdJobStatus.parse(output)
        #expect(status.lastExitCode == nil)
    }

    @Test("稼働中で last exit code = 0 → hasFailed=false")
    func runningJobHasNotFailed() {
        let output = """
        gui/501/io.kanata.kanata.dev = {
            runs = 2
            pid = 12345
            last exit code = 0
        }
        """
        let status = LaunchdJobStatus.parse(output)
        #expect(status.isRunning == true)
        #expect(status.lastExitCode == 0)
        #expect(status.hasFailed == false)
    }

    // MARK: - 落ちたサンプル

    @Test("pid 行なし・last exit code = 78 → isRunning=false, hasFailed=true")
    func failedJobExitCode78() {
        let output = """
        gui/501/io.kanata.kanata.dev = {
            active count = 0
            path = /Users/user/Library/LaunchAgents/io.kanata.kanata.dev.plist
            type = LaunchAgent
            state = waiting

            runs = 3
            last exit code = 78
        }
        """
        let status = LaunchdJobStatus.parse(output)
        #expect(status.isRunning == false)
        #expect(status.pid == nil)
        #expect(status.lastExitCode == 78)
        #expect(status.hasFailed == true)
    }

    @Test("pid 行なし・last exit code = 1 → hasFailed=true")
    func failedJobExitCode1() {
        let output = """
        gui/501/io.kanata.kanata.dev = {
            runs = 5
            last exit code = 1
        }
        """
        let status = LaunchdJobStatus.parse(output)
        #expect(status.isRunning == false)
        #expect(status.lastExitCode == 1)
        #expect(status.hasFailed == true)
    }

    // MARK: - last exit code 行なし

    @Test("last exit code 行なし → lastExitCode=nil, hasFailed=false")
    func noExitCodeLine() {
        let output = """
        gui/501/io.kanata.kanata.dev = {
            active count = 0
            state = waiting
        }
        """
        let status = LaunchdJobStatus.parse(output)
        #expect(status.isRunning == false)
        #expect(status.lastExitCode == nil)
        // lastExitCode が nil のとき hasFailed は false(安全側)
        #expect(status.hasFailed == false)
    }

    // MARK: - raw 保持

    @Test("raw に元の出力文字列が保持される")
    func rawOutputPreserved() {
        let output = "pid = 99\nlast exit code = 0"
        let status = LaunchdJobStatus.parse(output)
        #expect(status.raw == output)
    }

    // MARK: - インデント・空白の揺れ

    @Test("行頭インデントがあっても正しくパースできる")
    func indentedLines() {
        // launchctl 出力は通常インデントされた行で返る
        let output = """
            pid = 42
            last exit code = 0
        """
        let status = LaunchdJobStatus.parse(output)
        #expect(status.isRunning == true)
        #expect(status.pid == 42)
        #expect(status.lastExitCode == 0)
    }
}
