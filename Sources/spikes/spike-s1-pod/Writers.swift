// Writers.swift — Concrete Writer/ReaderStream implementations for spike-s1-pod.
// These are ADR-0007 spike-only helpers; do not promote to production targets.

import Containerization
import Foundation

/// Writes all received data to a file, creating it if needed.
final class FileWriter: Writer, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()

    init(url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        self.handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        handle.write(data)
    }

    func close() throws {
        try handle.close()
    }
}

/// Tees incoming data to both a FileWriter and to a callback (for live display).
final class TeeWriter: Writer, @unchecked Sendable {
    private let fileWriter: FileWriter
    private let onData: @Sendable (Data) -> Void
    private let lock = NSLock()

    init(fileWriter: FileWriter, onData: @Sendable @escaping (Data) -> Void) {
        self.fileWriter = fileWriter
        self.onData = onData
    }

    func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        try fileWriter.write(data)
        onData(data)
    }

    func close() throws {
        try fileWriter.close()
    }
}

/// Streams data from an AsyncStream<Data>-backed pipe — implements ReaderStream for exec stdin.
final class PipeReaderStream: ReaderStream, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let asyncStream: AsyncStream<Data>

    init() {
        var cont: AsyncStream<Data>.Continuation!
        self.asyncStream = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    func stream() -> AsyncStream<Data> { asyncStream }

    func send(_ data: Data) { continuation.yield(data) }
    func finish() { continuation.finish() }
}
