import Logging

// LoggingSystem.bootstrap は一度だけ呼べる — ファイルスコープで初期化。
// main.swift に置くと Swift が top-level statement と判断して @main と衝突するため
// 別ファイルに分離している。
nonisolated(unsafe) private let _bootstrapOnce: Void = {
    LoggingSystem.bootstrap { label in
        var h = StreamLogHandler.standardError(label: label)
        h.logLevel = .debug
        return h
    }
}()

func makeLogger(label: String) -> Logger {
    _ = _bootstrapOnce
    return Logger(label: label)
}
