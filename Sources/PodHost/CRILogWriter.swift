// CRILogWriter — コンテナの stdout/stderr を CRI ログ形式でホストファイルに書き込む Writer 実装
//
// CRI ログ形式 (kubelet 流儀):
//   <RFC3339Nano> <stream> <tag> <message>\n
//   stream: "stdout" または "stderr"
//   tag:    "P"(partial: 改行なしで続く) または "F"(full: 改行あり)
//   message: 元の行内容(末尾改行なし)
//
// 例:
//   2026-06-13T12:34:56.789012Z stdout F hello world
//   2026-06-13T12:34:56.789012Z stdout P first part
//   2026-06-13T12:34:56.789012Z stderr F error line
//
// ローテート:
//   ファイルが maxBytes を超えたら .1 にリネームして新規作成する。
//   世代数は 1 (current + previous)。
//
// 使い方:
//   let log = CRILogFile(path: "…/container.log")
//   config.process.stdout = log.stdoutWriter
//   config.process.stderr = log.stderrWriter

import Containerization
import Foundation

// MARK: - CRILogFile (shared file handle + rotation)

final class CRILogFile: @unchecked Sendable {
    private let path: String
    private let maxBytes: Int
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var currentSize: Int = 0

    // per-stream pending buffers (行境界を跨いだ chunk の残り)
    private var pendingOut = Data()
    private var pendingErr = Data()

    // close 済みフラグ — close 後の write は無視
    private var outClosed = false
    private var errClosed = false

    init(path: String, maxBytes: Int = 10 * 1024 * 1024) {
        self.path = path
        self.maxBytes = maxBytes
    }

    // stdout / stderr それぞれの Writer を返す
    var stdoutWriter: CRIStreamWriter { CRIStreamWriter(file: self, stream: "stdout") }
    var stderrWriter: CRIStreamWriter { CRIStreamWriter(file: self, stream: "stderr") }

    /// コンテナ起動時にログファイルを eager に生成する。
    /// 既定の書き込みは遅延生成(初回 write まで openOrCreate しない)だが、それだと
    /// 出力ゼロのコンテナ(例: `sleep 3600`)では log ファイルが永遠に作られず、
    /// kubelet の /containerLogs が fileExists で 404 を返してしまう。
    /// CRI ランタイム同様に「コンテナ作成時点でログファイルが空で存在する」ことを
    /// 保証し、`kubectl logs` が無出力コンテナに対して空 200 を返せるようにする。
    func ensureCreated() {
        lock.withLock {
            if fileHandle == nil { openOrCreate() }
        }
    }

    // MARK: - Internal (called by CRIStreamWriter)

    func writeData(_ data: Data, stream: String) {
        lock.withLock {
            // close 済みストリームへの write は無視
            if stream == "stdout" && outClosed { return }
            if stream != "stdout" && errClosed { return }
            if fileHandle == nil { openOrCreate() }
            switch stream {
            case "stdout": pendingOut.append(data)
            default:       pendingErr.append(data)
            }
            flushLines(stream: stream)
        }
    }

    func closeStream(_ stream: String) {
        lock.withLock {
            // 二重 close は無視
            if stream == "stdout" {
                guard !outClosed else { return }
                outClosed = true
            } else {
                guard !errClosed else { return }
                errClosed = true
            }
            let buf: Data
            switch stream {
            case "stdout": buf = pendingOut
            default:       buf = pendingErr
            }
            if !buf.isEmpty {
                let line = String(decoding: buf, as: UTF8.self)
                appendRaw(makeCRILine(message: line, stream: stream, tag: "P"))
                switch stream {
                case "stdout": pendingOut.removeAll()
                default:       pendingErr.removeAll()
                }
            }
            // 両ストリームが close 済みになったらファイルハンドルを閉じる
            if outClosed && errClosed {
                try? fileHandle?.close()
                fileHandle = nil
            }
        }
    }

    // MARK: - Private

    private func flushLines(stream: String) {
        while true {
            let buf: Data
            switch stream {
            case "stdout": buf = pendingOut
            default:       buf = pendingErr
            }
            guard let nlIdx = buf.firstIndex(of: UInt8(ascii: "\n")) else { break }
            let lineData = buf[buf.startIndex..<nlIdx]
            let line = String(decoding: lineData, as: UTF8.self)
            appendRaw(makeCRILine(message: line, stream: stream, tag: "F"))
            let rest = buf[buf.index(after: nlIdx)...]
            switch stream {
            case "stdout": pendingOut = Data(rest)
            default:       pendingErr = Data(rest)
            }
        }
    }

    private func makeCRILine(message: String, stream: String, tag: String) -> String {
        "\(rfc3339Nano(Date())) \(stream) \(tag) \(message)\n"
    }

    private func appendRaw(_ entry: String) {
        guard let fh = fileHandle else { return }
        let bytes = Data(entry.utf8)
        do {
            try fh.write(contentsOf: bytes)
            currentSize += bytes.count
            if currentSize >= maxBytes { rotate() }
        } catch {
            // 書き込み失敗は silent — ログ喪失はあり得るが Pod 動作を止めない
        }
    }

    private func openOrCreate() {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
        guard let fh = FileHandle(forWritingAtPath: path) else { return }
        // 末尾に追記 (kanata 再起動をまたいで書き続ける)
        try? fh.seekToEnd()
        currentSize = (try? fh.offset()).map(Int.init) ?? 0
        fileHandle = fh
    }

    private func rotate() {
        try? fileHandle?.close()
        fileHandle = nil
        let rotated = path + ".1"
        let fm = FileManager.default
        try? fm.removeItem(atPath: rotated)
        try? fm.moveItem(atPath: path, toPath: rotated)
        currentSize = 0
        openOrCreate()
    }
}

// MARK: - CRIStreamWriter (Writer adapter per stream)

final class CRIStreamWriter: Writer, @unchecked Sendable {
    private let file: CRILogFile
    private let stream: String

    fileprivate init(file: CRILogFile, stream: String) {
        self.file = file
        self.stream = stream
    }

    func write(_ data: Data) throws {
        file.writeData(data, stream: stream)
    }

    func close() throws {
        file.closeStream(stream)
    }
}

// MARK: - RFC3339Nano formatter

// ISO8601DateFormatter は Sendable 非準拠だが、一度設定した後は読み取り専用で使うため安全。
nonisolated(unsafe) private let _criDateFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private func rfc3339Nano(_ date: Date) -> String {
    // ISO8601DateFormatter の fractionalSeconds は最大 6 桁(マイクロ秒)。
    // CRI 仕様はナノ秒推奨だが kubelet 実装も 6〜9 桁が混在するため 6 桁で十分。
    _criDateFormatter.string(from: date)
}
