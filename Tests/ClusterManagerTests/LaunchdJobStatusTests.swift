// Tests/ClusterManagerTests/LaunchdJobStatusTests.swift

import Foundation
import Testing

@testable import ClusterManager

@Suite("LaunchdJobStatus.parse")
struct LaunchdJobStatusTests {

    // MARK: - Running samples

    @Test("isRunning=true when pid line is present")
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

    @Test("running job with last exit code = (never exited) → lastExitCode=nil")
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

    @Test("running with last exit code = 0 → hasFailed=false")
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

    // MARK: - Failed samples

    @Test("no pid line, last exit code = 78 → isRunning=false, hasFailed=true")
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

    @Test("no pid line, last exit code = 1 → hasFailed=true")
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

    // MARK: - No last exit code line

    @Test("no last exit code line → lastExitCode=nil, hasFailed=false")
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
        // hasFailed is false when lastExitCode is nil (safe default)
        #expect(status.hasFailed == false)
    }

    // MARK: - raw preservation

    @Test("raw preserves the original output string")
    func rawOutputPreserved() {
        let output = "pid = 99\nlast exit code = 0"
        let status = LaunchdJobStatus.parse(output)
        #expect(status.raw == output)
    }

    // MARK: - Indent and whitespace variation

    @Test("correctly parsed even with leading indentation on lines")
    func indentedLines() {
        // launchctl output normally returns indented lines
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
