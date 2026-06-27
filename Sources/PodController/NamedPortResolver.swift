// NamedPortResolver.swift — shared probe/lifecycle/service named-port resolution
//
// In Kubernetes a containerPort may carry a name (`- containerPort: 8080, name: http`).
// Probes (httpGet/tcpSocket) and lifecycle hooks can reference that name instead of a number.
// This resolver maps an IntOrString port to a concrete port number:
//   - numeric IntOrString -> that integer
//   - string name         -> the matching containerPort by name
//   - unresolvable name    -> nil (the caller decides the fallback)
//
// IntOrString holds a private internal value, so it is decoded via JSON encoding —
// the int case encodes as `80`, the string case as `"http"`.

import Foundation
import SwiftkubeModel

// MARK: - NamedPortResolver

enum NamedPortResolver {
    /// Resolve a probe/lifecycle/service IntOrString port to a concrete port number.
    /// - numeric IntOrString -> that integer
    /// - string name         -> containerPorts[].containerPort whose name matches
    /// - unresolvable name    -> nil (caller decides fallback)
    static func resolve(_ port: IntOrString, containerPorts: [core.v1.ContainerPort]?) -> Int? {
        guard let raw = stringify(port) else { return nil }
        // int case: "80", string case: "http" (quotes already trimmed by stringify).
        if let intValue = Int(raw) {
            return intValue
        }
        // Named port: match by name against the container's declared ports.
        return containerPorts?.first { $0.name == raw }.map { Int($0.containerPort) }
    }

    /// Stringifies an IntOrString via JSON encoding, trimming the surrounding quotes
    /// present in the string case. Returns the raw int text or the bare name.
    private static func stringify(_ value: IntOrString) -> String? {
        guard let data = try? JSONEncoder().encode(value),
            let str = String(data: data, encoding: .utf8)
        else { return nil }
        // int case: "80", string case: "\"http\""
        return str.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
}
