// CRILogWriter — Writer implementation that writes container stdout/stderr to a host file in CRI log format
//
// CRI log format (kubelet convention):
//   <RFC3339Nano> <stream> <tag> <message>\n
//   stream: "stdout" or "stderr"
//   tag:    "P" (partial: continues without a newline) or "F" (full: followed by a newline)
//   message: original line content without a trailing newline
//
// Example:
//   2026-06-13T12:34:56.789012Z stdout F hello world
//   2026-06-13T12:34:56.789012Z stdout P first part
//   2026-06-13T12:34:56.789012Z stderr F error line
//
// Rotation:
//   When the file exceeds maxBytes, rename it to .1 and create a new one.
//   Generations: 1 (current + previous).
//
// Usage:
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

    // Per-stream pending buffers (remainder of a chunk that spans a line boundary).
    private var pendingOut = Data()
    private var pendingErr = Data()

    // Closed flags — writes after close are ignored.
    private var outClosed = false
    private var errClosed = false

    init(path: String, maxBytes: Int = 10 * 1024 * 1024) {
        self.path = path
        self.maxBytes = maxBytes
    }

    // Returns a Writer for stdout and stderr respectively.
    var stdoutWriter: CRIStreamWriter { CRIStreamWriter(file: self, stream: "stdout") }
    var stderrWriter: CRIStreamWriter { CRIStreamWriter(file: self, stream: "stderr") }

    /// Eagerly creates the log file at container startup.
    /// Normally, file creation is lazy (openOrCreate is deferred until the first write),
    /// but for containers that produce no output (e.g. `sleep 3600`) the log file
    /// would never be created, causing kubelet's /containerLogs to return 404 on fileExists.
    /// Guarantees that the log file exists (empty) at container creation time, just like a CRI runtime,
    /// so that `kubectl logs` returns an empty 200 for containers with no output.
    func ensureCreated() {
        lock.withLock {
            if fileHandle == nil { openOrCreate() }
        }
    }

    // MARK: - Internal (called by CRIStreamWriter)

    func writeData(_ data: Data, stream: String) {
        lock.withLock {
            // Ignore writes to a closed stream.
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
            // Ignore double-close.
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
            // Close the file handle when both streams are closed.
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
            // Write failures are silent — log loss is possible but Pod operation is not interrupted.
        }
    }

    private func openOrCreate() {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
        guard let fh = FileHandle(forWritingAtPath: path) else { return }
        // Seek to the end to append (continues writing across kanata restarts).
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

// ISO8601DateFormatter does not conform to Sendable, but is safe here because it is read-only after initial setup.
nonisolated(unsafe) private let _criDateFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private func rfc3339Nano(_ date: Date) -> String {
    // ISO8601DateFormatter's fractionalSeconds precision is at most 6 digits (microseconds).
    // The CRI spec recommends nanoseconds, but kubelet implementations mix 6–9 digits, so 6 digits is sufficient.
    _criDateFormatter.string(from: date)
}
