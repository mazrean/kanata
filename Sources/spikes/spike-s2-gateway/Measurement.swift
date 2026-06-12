// Measurement.swift — Simple elapsed-time measurement helpers for spike-s1-pod.

import Foundation

struct Measurement {
    let label: String
    let elapsedMs: Double

    /// 経過時間を計測しながら値を返すオーバーロード
    static func measure<T: Sendable>(_ label: String, block: () async throws -> T) async throws -> (value: T, measurement: Measurement) {
        let start = Date()
        let value = try await block()
        let ms = Date().timeIntervalSince(start) * 1000
        return (value, Measurement(label: label, elapsedMs: ms))
    }

    /// 戻り値不要の場合の簡易版
    static func measure(_ label: String, block: () async throws -> Void) async throws -> Measurement {
        let start = Date()
        try await block()
        let ms = Date().timeIntervalSince(start) * 1000
        return Measurement(label: label, elapsedMs: ms)
    }
}

struct MeasurementTable {
    private(set) var rows: [Measurement] = []

    mutating func add(_ m: Measurement) { rows.append(m) }

    func print() {
        Swift.print("\n=== 計測結果 ===")
        for row in rows {
            Swift.print(String(format: "  %-40@  %7.1f ms", row.label as NSString, row.elapsedMs))
        }
        Swift.print("===============\n")
    }
}
