import Foundation
import Logging

// MARK: - HealthProbeResult

/// Result of a single apiserver health probe (GET /readyz or /livez).
///
/// Distinguishes three states so the waiter can act accordingly:
///   - `.ok`         — server replied 200; health check passed.
///   - `.notReady`   — server is reachable but replied non-200 (e.g. 503).
///   - `.unreachable` — transport/TLS error; server not yet listening.
public enum HealthProbeResult: Sendable, Equatable {
    /// Server replied HTTP 200.
    case ok
    /// Server replied a non-200 HTTP status (e.g. 503 while starting).
    case notReady(statusCode: Int)
    /// Connection refused, TLS handshake not yet possible, or other transport error.
    case unreachable(reason: String)

    /// Returns true only when the probe got a 200.
    public var isReady: Bool {
        if case .ok = self { return true }
        return false
    }
}

// MARK: - PodReadinessInfo

/// Minimal Kubernetes pod fields the waiter needs to judge readiness.
///
/// Decoded from GET /api/v1/namespaces/<ns>/pods JSON.
/// Only the fields needed for readiness judgement are decoded; everything
/// else is ignored to avoid coupling to a specific K8s version.
public struct PodReadinessInfo: Sendable {
    public let name: String
    /// e.g. "Running", "Pending", "Succeeded", "Failed", "Unknown"
    public let phase: String?
    /// Value of the `Ready` condition (`"True"` or `"False"` or `"Unknown"`).
    public let readyConditionStatus: String?
    /// All container statuses showing `ready: true`.
    public let allContainersReady: Bool
    /// Pod annotations (e.g. `kubernetes.io/config.mirror` for static pods).
    public let annotations: [String: String]

    public init(
        name: String,
        phase: String?,
        readyConditionStatus: String?,
        allContainersReady: Bool,
        annotations: [String: String] = [:]
    ) {
        self.name = name
        self.phase = phase
        self.readyConditionStatus = readyConditionStatus
        self.allContainersReady = allContainersReady
        self.annotations = annotations
    }

    /// Convenience: pod is running and all containers are ready.
    public var isReady: Bool {
        phase == "Running" && readyConditionStatus == "True" && allContainersReady
    }
}

// MARK: - ControlPlaneHealthClient

/// Read-only helper that the readiness waiter calls to poll the apiserver.
///
/// All methods are non-throwing on transport failure — the caller receives
/// a typed result and decides how to handle it.  This design lets the waiter
/// retry without special-casing Swift errors.
///
/// Uses the existing `RawRestClient` for HTTP transport so TLS/kubeconfig
/// plumbing is not duplicated.
public struct ControlPlaneHealthClient: Sendable {

    private let client: any RawRestClient
    private let logger: Logger

    public init(client: any RawRestClient, logger: Logger = Logger(label: "kanata.health")) {
        self.client = client
        self.logger = logger
    }

    // MARK: - Health probe

    /// Probe `GET /readyz` and return a typed result.
    ///
    /// Never throws.  Transport failures (connection refused, TLS not yet up)
    /// map to `.unreachable`; non-200 HTTP replies map to `.notReady`.
    public func probeReadyz() async -> HealthProbeResult {
        await probe(path: "/readyz")
    }

    /// Probe `GET /livez` and return a typed result.
    ///
    /// Never throws.  Same semantics as `probeReadyz()`.
    public func probeLivez() async -> HealthProbeResult {
        await probe(path: "/livez")
    }

    private func probe(path: String) async -> HealthProbeResult {
        do {
            let response = try await client.get(path: path)
            if response.statusCode == 200 {
                logger.debug("ControlPlaneHealthClient: \(path) → ok")
                return .ok
            }
            logger.debug("ControlPlaneHealthClient: \(path) → notReady(\(response.statusCode))")
            return .notReady(statusCode: response.statusCode)
        } catch {
            // Connection refused, TLS error, timeout, etc. — server not yet up.
            let reason = "\(error)"
            logger.debug("ControlPlaneHealthClient: \(path) → unreachable: \(reason)")
            return .unreachable(reason: reason)
        }
    }

    // MARK: - Pod list

    /// List pods in `namespace` and return minimal readiness info for each.
    ///
    /// Returns an empty array when the namespace has no pods.
    /// Throws on HTTP errors (non-2xx) or JSON decode failures — these are
    /// genuine unexpected errors the waiter should surface, not transient
    /// connection failures.
    public func listPods(namespace: String) async throws -> [PodReadinessInfo] {
        let path = "/api/v1/namespaces/\(namespace)/pods"
        let response = try await client.get(path: path)

        guard (200..<300).contains(response.statusCode) else {
            let body = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            throw ControlPlaneHealthError.podListFailed(statusCode: response.statusCode, body: body)
        }

        guard let data = response.body else {
            // Empty body on success → no pods
            return []
        }

        let list = try JSONDecoder().decode(RawPodList.self, from: data)
        return list.items.map { $0.toReadinessInfo() }
    }

    // MARK: - Single pod GET

    /// Fetches a single mirror pod by name (small response).
    ///
    /// GET /api/v1/namespaces/<ns>/pods/<name>.
    /// A 404 (NotFound) is treated as "does not exist yet" and returns nil (does not throw).
    /// Any other non-2xx or decode failure throws (the caller treats it as transient and continues polling).
    public func getPod(name: String, namespace: String) async throws -> PodReadinessInfo? {
        let path = "/api/v1/namespaces/\(namespace)/pods/\(name)"
        let response = try await client.get(path: path)

        if response.statusCode == 404 {
            logger.debug("ControlPlaneHealthClient: \(path) → 404 (not yet)")
            return nil
        }

        guard (200..<300).contains(response.statusCode) else {
            let body = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            throw ControlPlaneHealthError.getPodFailed(statusCode: response.statusCode, body: body)
        }

        guard let data = response.body else {
            // 2xx but no body
            return nil
        }

        let raw = try JSONDecoder().decode(RawPod.self, from: data)
        return raw.toReadinessInfo()
    }

    // MARK: - ServiceAccount existence

    /// Checks whether the specified ServiceAccount exists (does not decode the body).
    ///
    /// GET /api/v1/namespaces/<ns>/serviceaccounts/<name>.
    /// 200 → true (exists), 404 → false (not yet created).
    /// Any other non-2xx throws (the caller treats it as transient and continues polling).
    ///
    /// Purpose: the `default/default` SA is created per namespace by the serviceaccount controller
    /// in kube-controller-manager. Without it, pod creation fails with
    /// "error looking up service account default/default" (Forbidden), so we wait for its
    /// existence as the final gate for cluster readiness.
    public func serviceAccountExists(name: String, namespace: String) async throws -> Bool {
        let path = "/api/v1/namespaces/\(namespace)/serviceaccounts/\(name)"
        let response = try await client.get(path: path)

        if response.statusCode == 404 {
            logger.debug("ControlPlaneHealthClient: \(path) → 404 (not yet)")
            return false
        }
        if (200..<300).contains(response.statusCode) {
            return true
        }

        let body = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        throw ControlPlaneHealthError.serviceAccountGetFailed(statusCode: response.statusCode, body: body)
    }
}

// MARK: - ControlPlaneHealthError

public enum ControlPlaneHealthError: Error, CustomStringConvertible {
    case podListFailed(statusCode: Int, body: String)
    case getPodFailed(statusCode: Int, body: String)
    case serviceAccountGetFailed(statusCode: Int, body: String)

    public var description: String {
        switch self {
        case .podListFailed(let code, let body):
            return "pod list returned \(code): \(body)"
        case .getPodFailed(let code, let body):
            return "pod GET returned \(code): \(body)"
        case .serviceAccountGetFailed(let code, let body):
            return "serviceaccount GET returned \(code): \(body)"
        }
    }
}

// MARK: - Internal JSON structs (minimal Decodable, not public API)
//
// K8s returns arrays as null or missing when empty; use decodeIfPresent
// throughout and treat nil as empty — same pattern as RawEndpointSlice.

private struct RawPodList: Decodable {
    let items: [RawPod]

    private enum CodingKeys: String, CodingKey { case items }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decodeIfPresent([RawPod].self, forKey: .items) ?? []
    }
}

private struct RawPod: Decodable {
    let metadata: RawPodMeta
    let status: RawPodStatus?

    func toReadinessInfo() -> PodReadinessInfo {
        let readyCondition = status?.conditions?.first { $0.type == "Ready" }?.status
        let allContainers: Bool = {
            guard let statuses = status?.containerStatuses, !statuses.isEmpty else {
                // No containerStatuses yet → not ready
                return false
            }
            return statuses.allSatisfy { $0.ready == true }
        }()
        return PodReadinessInfo(
            name: metadata.name,
            phase: status?.phase,
            readyConditionStatus: readyCondition,
            allContainersReady: allContainers,
            annotations: metadata.annotations ?? [:]
        )
    }
}

private struct RawPodMeta: Decodable {
    let name: String
    let annotations: [String: String]?

    private enum CodingKeys: String, CodingKey { case name, annotations }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        // annotations can be null or absent
        annotations = try container.decodeIfPresent([String: String].self, forKey: .annotations)
    }
}

private struct RawPodStatus: Decodable {
    /// e.g. "Running", "Pending", "Succeeded", "Failed", "Unknown"
    let phase: String?
    let conditions: [RawPodCondition]?
    let containerStatuses: [RawContainerStatus]?

    private enum CodingKeys: String, CodingKey {
        case phase, conditions, containerStatuses
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        phase = try container.decodeIfPresent(String.self, forKey: .phase)
        conditions = try container.decodeIfPresent([RawPodCondition].self, forKey: .conditions)
        containerStatuses = try container.decodeIfPresent([RawContainerStatus].self, forKey: .containerStatuses)
    }
}

private struct RawPodCondition: Decodable {
    /// e.g. "Ready", "PodScheduled", "ContainersReady", "Initialized"
    let type: String
    /// "True", "False", or "Unknown"
    let status: String
}

private struct RawContainerStatus: Decodable {
    let ready: Bool?

    private enum CodingKeys: String, CodingKey { case ready }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ready = try container.decodeIfPresent(Bool.self, forKey: .ready)
    }
}
