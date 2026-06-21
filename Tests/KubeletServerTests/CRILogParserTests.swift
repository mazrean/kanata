import Foundation
import Testing

@testable import KubeletServer

// MARK: - CRILogParser tests

@Suite("CRILogParser")
struct CRILogParserTests {

    // MARK: parseLine

    @Test("correctly parses a stdout F line")
    func parseStdoutFull() {
        let line = "2026-06-13T03:51:03.123456Z stdout F hello world"
        let entry = CRILogParser.parseLine(line)
        #expect(entry != nil)
        #expect(entry?.stream == .stdout)
        #expect(entry?.partial == false)
        #expect(entry?.body == "hello world")
    }

    @Test("correctly parses a stderr P (partial) line")
    func parseStderrPartial() {
        let line = "2026-06-13T03:51:03.000000001Z stderr P partial"
        let entry = CRILogParser.parseLine(line)
        #expect(entry != nil)
        #expect(entry?.stream == .stderr)
        #expect(entry?.partial == true)
        #expect(entry?.body == "partial")
    }

    @Test("parses a line with spaces in the body")
    func parseBodyWithSpaces() {
        let line = "2026-06-13T00:00:00.000000Z stdout F hello beautiful world"
        let entry = CRILogParser.parseLine(line)
        #expect(entry?.body == "hello beautiful world")
    }

    @Test("parses a line with an empty body")
    func parseEmptyBody() {
        let line = "2026-06-13T00:00:00.000000Z stdout F "
        let entry = CRILogParser.parseLine(line)
        #expect(entry != nil)
        #expect(entry?.body == "")
    }

    @Test("returns nil for a line with too few fields")
    func parseInvalidTooFewFields() {
        let line = "2026-06-13T00:00:00.000000Z stdout"
        let entry = CRILogParser.parseLine(line)
        #expect(entry == nil)
    }

    @Test("returns nil for a line with an invalid timestamp")
    func parseInvalidTimestamp() {
        let line = "not-a-timestamp stdout F hello"
        let entry = CRILogParser.parseLine(line)
        #expect(entry == nil)
    }

    @Test("returns nil for a line with an invalid stream")
    func parseInvalidStream() {
        let line = "2026-06-13T00:00:00.000000Z stdx F hello"
        let entry = CRILogParser.parseLine(line)
        #expect(entry == nil)
    }

    // MARK: formatEntry

    @Test("timestamps=false returns body only")
    func formatNoTimestamp() {
        let line = "2026-06-13T03:51:03.123456Z stdout F hello"
        let entry = CRILogParser.parseLine(line)!
        let formatted = CRILogParser.formatEntry(entry, includeTimestamp: false)
        #expect(formatted == "hello\n")
    }

    @Test("timestamps=true returns with timestamp")
    func formatWithTimestamp() {
        let line = "2026-06-13T03:51:03.123456Z stdout F hello"
        let entry = CRILogParser.parseLine(line)!
        let formatted = CRILogParser.formatEntry(entry, includeTimestamp: true)
        #expect(formatted.hasSuffix(" hello\n"))
        #expect(formatted.contains("2026-06-13"))
    }
}

// MARK: - ContainerLogsQuery tests

@Suite("ContainerLogsQuery")
struct ContainerLogsQueryTests {

    @Test("effectiveSinceDate when only sinceSeconds is specified")
    func effectiveSinceDateFromSeconds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let query = ContainerLogsQuery(sinceSeconds: 60)
        let since = query.effectiveSinceDate(relativeTo: now)
        #expect(since != nil)
        #expect(abs(since!.timeIntervalSince1970 - (1_000_000 - 60)) < 0.001)
    }

    @Test("effectiveSinceDate when only sinceTime is specified")
    func effectiveSinceDateFromTime() {
        let target = Date(timeIntervalSince1970: 500_000)
        let query = ContainerLogsQuery(sinceTime: target)
        let since = query.effectiveSinceDate()
        #expect(since == target)
    }

    @Test("takes the newer value when both sinceSeconds and sinceTime are specified")
    func effectiveSinceDateTakesNewer() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // Date derived from sinceSeconds (now - 10s = 999990)
        // Date specified by sinceTime (999980)
        // → sinceSeconds is newer, so it wins
        let query = ContainerLogsQuery(
            sinceSeconds: 10,
            sinceTime: Date(timeIntervalSince1970: 999_980)
        )
        let since = query.effectiveSinceDate(relativeTo: now)
        #expect(abs(since!.timeIntervalSince1970 - (1_000_000 - 10)) < 0.001)
    }

    @Test("returns nil when both are nil")
    func effectiveSinceDateNilWhenNoConstraint() {
        let query = ContainerLogsQuery()
        #expect(query.effectiveSinceDate() == nil)
    }
}

// MARK: - ContainerLogsFilter tests

@Suite("ContainerLogsFilter")
struct ContainerLogsFilterTests {

    private func makeEntry(tsOffset: TimeInterval = 0, body: String = "msg") -> CRILogEntry {
        CRILogEntry(
            timestamp: Date(timeIntervalSince1970: 1_000_000 + tsOffset),
            stream: .stdout,
            partial: false,
            body: body
        )
    }

    // MARK: passesTimeFilter

    @Test("sinceDate=nil passes all entries")
    func timeFilterNilSinceDate() {
        let entry = makeEntry()
        #expect(ContainerLogsFilter.passesTimeFilter(entry, sinceDate: nil))
    }

    @Test("passes entries newer than sinceDate")
    func timeFilterPassesNewerEntry() {
        let entry = makeEntry(tsOffset: 10)
        let since = Date(timeIntervalSince1970: 1_000_000)
        #expect(ContainerLogsFilter.passesTimeFilter(entry, sinceDate: since))
    }

    @Test("passes entry with timestamp equal to sinceDate (boundary value)")
    func timeFilterPassesSameTimestamp() {
        let ts = Date(timeIntervalSince1970: 1_000_000)
        let entry = makeEntry(tsOffset: 0)
        #expect(ContainerLogsFilter.passesTimeFilter(entry, sinceDate: ts))
    }

    @Test("blocks entries older than sinceDate")
    func timeFilterBlocksOlderEntry() {
        let entry = makeEntry(tsOffset: -1)
        let since = Date(timeIntervalSince1970: 1_000_000)
        #expect(!ContainerLogsFilter.passesTimeFilter(entry, sinceDate: since))
    }

    // MARK: applyTailLines

    @Test("tailLines=nil returns all entries")
    func tailLinesNil() {
        let entries = (0..<5).map { makeEntry(tsOffset: Double($0)) }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: nil)
        #expect(result.count == 5)
    }

    @Test("tailLines=3 returns the last 3 entries")
    func tailLinesThree() {
        let entries = (0..<5).map { makeEntry(tsOffset: Double($0), body: "msg\($0)") }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: 3)
        #expect(result.count == 3)
        #expect(result.first?.body == "msg2")
        #expect(result.last?.body == "msg4")
    }

    @Test("returns all entries when tailLines exceeds entry count")
    func tailLinesExceedsCount() {
        let entries = (0..<3).map { makeEntry(tsOffset: Double($0)) }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: 10)
        #expect(result.count == 3)
    }

    @Test("tailLines=0 returns empty")
    func tailLinesZero() {
        let entries = (0..<3).map { makeEntry(tsOffset: Double($0)) }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: 0)
        #expect(result.count == 0)
    }

    // MARK: applyLimitBytes

    @Test("limitBytes=nil returns all lines")
    func limitBytesNil() {
        let lines = ["hello\n", "world\n"]
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: nil)
        #expect(result == lines)
    }

    @Test("does not return line 1 when limitBytes is exceeded by the first line")
    func limitBytesExceedsFirstLine() {
        let lines = ["hello\n", "world\n"]
        // "hello\n" is 6 bytes → not included when limitBytes=5
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: 5)
        #expect(result.isEmpty)
    }

    @Test("returns only the first line when limitBytes is exceeded at the second line")
    func limitBytesExceedsSecondLine() {
        let lines = ["hello\n", "world\n"]
        // "hello\n" = 6 bytes. With limitBytes=10: line 1 (6B) is OK; line 2 (+6B = 12B) exceeds
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: 10)
        #expect(result == ["hello\n"])
    }

    @Test("returns all lines when limitBytes covers all of them")
    func limitBytesCoversAll() {
        let lines = ["hello\n", "world\n"]
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: 100)
        #expect(result == lines)
    }
}
