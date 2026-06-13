import Foundation
import Testing

@testable import KubeletServer

// MARK: - CRILogParser tests

@Suite("CRILogParser")
struct CRILogParserTests {

    // MARK: parseLine

    @Test("stdout F 行を正しくパースする")
    func parseStdoutFull() {
        let line = "2026-06-13T03:51:03.123456Z stdout F hello world"
        let entry = CRILogParser.parseLine(line)
        #expect(entry != nil)
        #expect(entry?.stream == .stdout)
        #expect(entry?.partial == false)
        #expect(entry?.body == "hello world")
    }

    @Test("stderr P 行(partial)を正しくパースする")
    func parseStderrPartial() {
        let line = "2026-06-13T03:51:03.000000001Z stderr P partial"
        let entry = CRILogParser.parseLine(line)
        #expect(entry != nil)
        #expect(entry?.stream == .stderr)
        #expect(entry?.partial == true)
        #expect(entry?.body == "partial")
    }

    @Test("body にスペースが含まれる行をパースする")
    func parseBodyWithSpaces() {
        let line = "2026-06-13T00:00:00.000000Z stdout F hello beautiful world"
        let entry = CRILogParser.parseLine(line)
        #expect(entry?.body == "hello beautiful world")
    }

    @Test("body が空の行をパースする")
    func parseEmptyBody() {
        let line = "2026-06-13T00:00:00.000000Z stdout F "
        let entry = CRILogParser.parseLine(line)
        #expect(entry != nil)
        #expect(entry?.body == "")
    }

    @Test("フィールドが足りない行は nil を返す")
    func parseInvalidTooFewFields() {
        let line = "2026-06-13T00:00:00.000000Z stdout"
        let entry = CRILogParser.parseLine(line)
        #expect(entry == nil)
    }

    @Test("タイムスタンプが不正な行は nil を返す")
    func parseInvalidTimestamp() {
        let line = "not-a-timestamp stdout F hello"
        let entry = CRILogParser.parseLine(line)
        #expect(entry == nil)
    }

    @Test("stream が不正な行は nil を返す")
    func parseInvalidStream() {
        let line = "2026-06-13T00:00:00.000000Z stdx F hello"
        let entry = CRILogParser.parseLine(line)
        #expect(entry == nil)
    }

    // MARK: formatEntry

    @Test("timestamps=false は body のみ返す")
    func formatNoTimestamp() {
        let line = "2026-06-13T03:51:03.123456Z stdout F hello"
        let entry = CRILogParser.parseLine(line)!
        let formatted = CRILogParser.formatEntry(entry, includeTimestamp: false)
        #expect(formatted == "hello\n")
    }

    @Test("timestamps=true は タイムスタンプ付きで返す")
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

    @Test("sinceSeconds だけ指定した場合の effectiveSinceDate")
    func effectiveSinceDateFromSeconds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let query = ContainerLogsQuery(sinceSeconds: 60)
        let since = query.effectiveSinceDate(relativeTo: now)
        #expect(since != nil)
        #expect(abs(since!.timeIntervalSince1970 - (1_000_000 - 60)) < 0.001)
    }

    @Test("sinceTime だけ指定した場合の effectiveSinceDate")
    func effectiveSinceDateFromTime() {
        let target = Date(timeIntervalSince1970: 500_000)
        let query = ContainerLogsQuery(sinceTime: target)
        let since = query.effectiveSinceDate()
        #expect(since == target)
    }

    @Test("sinceSeconds と sinceTime の両方があるとき新しい方を採用する")
    func effectiveSinceDateTakesNewer() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // sinceSeconds で得られる日時(now - 10s = 999990)
        // sinceTime で指定した日時(999980)
        // → sinceSeconds の方が新しいので採用
        let query = ContainerLogsQuery(
            sinceSeconds: 10,
            sinceTime: Date(timeIntervalSince1970: 999_980)
        )
        let since = query.effectiveSinceDate(relativeTo: now)
        #expect(abs(since!.timeIntervalSince1970 - (1_000_000 - 10)) < 0.001)
    }

    @Test("両方 nil のとき nil を返す")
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

    @Test("sinceDate=nil は全エントリを通す")
    func timeFilterNilSinceDate() {
        let entry = makeEntry()
        #expect(ContainerLogsFilter.passesTimeFilter(entry, sinceDate: nil))
    }

    @Test("sinceDate より新しいエントリは通す")
    func timeFilterPassesNewerEntry() {
        let entry = makeEntry(tsOffset: 10)
        let since = Date(timeIntervalSince1970: 1_000_000)
        #expect(ContainerLogsFilter.passesTimeFilter(entry, sinceDate: since))
    }

    @Test("sinceDate と同じタイムスタンプのエントリは通す(境界値)")
    func timeFilterPassesSameTimestamp() {
        let ts = Date(timeIntervalSince1970: 1_000_000)
        let entry = makeEntry(tsOffset: 0)
        #expect(ContainerLogsFilter.passesTimeFilter(entry, sinceDate: ts))
    }

    @Test("sinceDate より古いエントリは通さない")
    func timeFilterBlocksOlderEntry() {
        let entry = makeEntry(tsOffset: -1)
        let since = Date(timeIntervalSince1970: 1_000_000)
        #expect(!ContainerLogsFilter.passesTimeFilter(entry, sinceDate: since))
    }

    // MARK: applyTailLines

    @Test("tailLines=nil は全エントリを返す")
    func tailLinesNil() {
        let entries = (0..<5).map { makeEntry(tsOffset: Double($0)) }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: nil)
        #expect(result.count == 5)
    }

    @Test("tailLines=3 は末尾 3 件を返す")
    func tailLinesThree() {
        let entries = (0..<5).map { makeEntry(tsOffset: Double($0), body: "msg\($0)") }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: 3)
        #expect(result.count == 3)
        #expect(result.first?.body == "msg2")
        #expect(result.last?.body == "msg4")
    }

    @Test("tailLines がエントリ数より多い場合は全件返す")
    func tailLinesExceedsCount() {
        let entries = (0..<3).map { makeEntry(tsOffset: Double($0)) }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: 10)
        #expect(result.count == 3)
    }

    @Test("tailLines=0 は空を返す")
    func tailLinesZero() {
        let entries = (0..<3).map { makeEntry(tsOffset: Double($0)) }
        let result = ContainerLogsFilter.applyTailLines(entries, tailLines: 0)
        #expect(result.count == 0)
    }

    // MARK: applyLimitBytes

    @Test("limitBytes=nil は全行を返す")
    func limitBytesNil() {
        let lines = ["hello\n", "world\n"]
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: nil)
        #expect(result == lines)
    }

    @Test("limitBytes が 1 行目で超えるとき 1 行目を返さない")
    func limitBytesExceedsFirstLine() {
        let lines = ["hello\n", "world\n"]
        // "hello\n" は 6 バイト → limitBytes=5 では含まれない
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: 5)
        #expect(result.isEmpty)
    }

    @Test("limitBytes が 2 行目で超えるとき 1 行目だけ返す")
    func limitBytesExceedsSecondLine() {
        let lines = ["hello\n", "world\n"]
        // "hello\n" = 6 バイト。limitBytes=10 では 1 行目(6B)は OK、2 行目(+6B=12B)で超過
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: 10)
        #expect(result == ["hello\n"])
    }

    @Test("limitBytes が全行分以上のとき全行を返す")
    func limitBytesCoversAll() {
        let lines = ["hello\n", "world\n"]
        let result = ContainerLogsFilter.applyLimitBytes(lines, limitBytes: 100)
        #expect(result == lines)
    }
}
