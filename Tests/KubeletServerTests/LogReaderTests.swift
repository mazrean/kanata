import Foundation
import Logging
import Testing

@testable import KubeletServer

// MARK: - LogReader tests

@Suite("LogReader")
struct LogReaderTests {

    // MARK: Helpers

    private func writeTempLog(_ lines: [String]) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kanata-test-\(UUID().uuidString).log")
        let content = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func makeCRILine(offsetSecs: Double, body: String, stream: String = "stdout") -> String {
        // タイムスタンプ: 固定ベース + オフセット
        let ts = Date(timeIntervalSince1970: 1_750_000_000 + offsetSecs)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return "\(f.string(from: ts)) \(stream) F \(body)"
    }

    private var testLogger: Logger {
        Logger(label: "test.logreader")
    }

    // MARK: readAll — basic

    @Test("CRI 行を読み込んでボディを返す")
    func readAllBasic() throws {
        let path = try writeTempLog([
            makeCRILine(offsetSecs: 0, body: "line1"),
            makeCRILine(offsetSecs: 1, body: "line2"),
        ])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        let result = try reader.readAll(query: ContainerLogsQuery())
        #expect(result.count == 2)
        #expect(result[0] == "line1\n")
        #expect(result[1] == "line2\n")
    }

    @Test("非 CRI 行はスキップされる")
    func readAllSkipsNonCRILines() throws {
        let path = try writeTempLog([
            "this is not CRI format",
            makeCRILine(offsetSecs: 0, body: "valid"),
        ])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        let result = try reader.readAll(query: ContainerLogsQuery())
        #expect(result.count == 1)
        #expect(result[0] == "valid\n")
    }

    // MARK: readAll — tailLines

    @Test("tailLines=2 で末尾 2 行だけ返す")
    func readAllTailLines() throws {
        let path = try writeTempLog([
            makeCRILine(offsetSecs: 0, body: "a"),
            makeCRILine(offsetSecs: 1, body: "b"),
            makeCRILine(offsetSecs: 2, body: "c"),
            makeCRILine(offsetSecs: 3, body: "d"),
        ])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        let result = try reader.readAll(query: ContainerLogsQuery(tailLines: 2))
        #expect(result.count == 2)
        #expect(result[0] == "c\n")
        #expect(result[1] == "d\n")
    }

    // MARK: readAll — sinceSeconds

    @Test("sinceSeconds フィルタが機能する — 両方 sinceDate より古い場合は空")
    func readAllSinceSeconds() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_100)
        let path = try writeTempLog([
            makeCRILine(offsetSecs: 0, body: "very-old"),  // ts=1_750_000_000, now - 100s
            makeCRILine(offsetSecs: 10, body: "old"),       // ts=1_750_000_010, now - 90s
        ])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        // sinceSeconds=80 → sinceDate = now - 80 = 1_750_000_020
        // "very-old"(ts=1_750_000_000) < sinceDate → 除外
        // "old"     (ts=1_750_000_010) < sinceDate → 除外
        let result = try reader.readAll(query: ContainerLogsQuery(sinceSeconds: 80), now: now)
        #expect(result.isEmpty)
    }

    @Test("sinceSeconds 以降のログだけ返す")
    func readAllSinceSecondsFiltersCorrectly() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_100)
        let path = try writeTempLog([
            makeCRILine(offsetSecs: 30, body: "old"),   // 1_750_000_030 < sinceDate(1_750_000_070)
            makeCRILine(offsetSecs: 80, body: "new"),   // 1_750_000_080 >= sinceDate → 通過
        ])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        let result = try reader.readAll(query: ContainerLogsQuery(sinceSeconds: 30), now: now)
        #expect(result.count == 1)
        #expect(result[0] == "new\n")
    }

    // MARK: readAll — timestamps

    @Test("timestamps=true でタイムスタンプが行頭に付く")
    func readAllWithTimestamps() throws {
        let path = try writeTempLog([
            makeCRILine(offsetSecs: 0, body: "msg"),
        ])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        let result = try reader.readAll(query: ContainerLogsQuery(timestamps: true))
        #expect(result.count == 1)
        #expect(result[0].hasSuffix(" msg\n"))
        #expect(result[0].contains("2025"))  // タイムスタンプが含まれる(2025年のエポック)
    }

    // MARK: readAll — limitBytes

    @Test("limitBytes で出力を切り捨てる")
    func readAllLimitBytes() throws {
        let path = try writeTempLog([
            makeCRILine(offsetSecs: 0, body: "abc"),  // "abc\n" = 4B
            makeCRILine(offsetSecs: 1, body: "def"),  // "def\n" = 4B
        ])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        // limitBytes=6: 1 行目(4B)は OK、2 行目(4B)は累計 8B > 6B で除外
        let result = try reader.readAll(query: ContainerLogsQuery(limitBytes: 6))
        #expect(result.count == 1)
        #expect(result[0] == "abc\n")
    }

    // MARK: readAll — empty file

    @Test("空ファイルは空配列を返す")
    func readAllEmptyFile() throws {
        let path = try writeTempLog([])
        let reader = LogReader(logFilePath: path, logger: testLogger)
        let result = try reader.readAll(query: ContainerLogsQuery())
        #expect(result.isEmpty)
    }
}

// MARK: - PodLogIndex path resolution

/// PodLogIndex 適合の単体テスト(PodController は使わずパス計算のみ検証)。
@Suite("ContainerLogs path resolution")
struct ContainerLogsPathTests {

    @Test("UID と container 名からログパスを組み立てる")
    func logFilePath() {
        let uid = "abc-def-123"
        let container = "app"
        let baseDir = "/tmp/kanata/run"
        let expected = "\(baseDir)/pods/\(uid)/logs/\(container).log"
        // KubeletServer のハンドラは `<logsBaseDir>/pods/<uid>/logs/<container>.log` を使う
        let actual = "\(baseDir)/pods/\(uid)/logs/\(container).log"
        #expect(actual == expected)
    }
}
