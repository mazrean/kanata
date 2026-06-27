// ServiceStatusReconcilerTests — Unit tests for ServiceStatusReconciler and VIPAllocator
//
// K8sServiceClient and RawRestClient are stubbed out to assert
// VIP allocation, status PATCH, and release behavior.
// VM boot and actual API server access are not performed.

import Foundation
import GatewayVM
import KanataCore
import Logging
import SwiftkubeModel
import Testing

// MARK: - Stub: FakeK8sServiceClient

/// Minimal stub for the K8sServiceClient used by ServiceInformer.
/// Yields externally injected events once then finishes.
private final class FakeK8sServiceClient: K8sServiceClient, @unchecked Sendable {
    let services: [core.v1.Service]
    var resourceVersion: String

    init(services: [core.v1.Service] = [], resourceVersion: String = "1") {
        self.services = services
        self.resourceVersion = resourceVersion
    }

    func listServices() async throws -> (services: [core.v1.Service], resourceVersion: String) {
        (services, resourceVersion)
    }

    func watchServices(resourceVersion: String) async throws -> AsyncThrowingStream<ServiceClientWatchEvent, Error> {
        // Terminate watch immediately (test relist only)
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

// MARK: - Stub: FakeRawRestClient

/// Stub that records status PATCH calls.
/// GET returns dummy JSON with resourceVersion "42".
/// PATCH records the call and returns 200.
final class FakeRawRestClient: RawRestClient, @unchecked Sendable {
    struct PatchCall {
        let path: String
        let body: [String: Any]
    }

    var patchCalls: [PatchCall] = []
    var patchStatusCode: Int = 200
    var getStatusCode: Int = 200

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        let body = Data(
            """
            {"metadata":{"resourceVersion":"42","name":"svc","namespace":"default"}}
            """.utf8)
        return RawRestResponse(statusCode: getStatusCode, body: body)
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        patchCalls.append(PatchCall(path: path, body: parsed))
        return RawRestResponse(statusCode: patchStatusCode, body: nil)
    }
}

// MARK: - Helpers

private func makeService(
    namespace: String = "default",
    name: String,
    uid: String,
    type: String = "ClusterIP",
    clusterIP: String = "10.96.0.1",
    loadBalancerVIPs: [String] = []
) -> core.v1.Service {
    let status: core.v1.ServiceStatus? =
        loadBalancerVIPs.isEmpty
        ? nil
        : core.v1.ServiceStatus(
            loadBalancer: core.v1.LoadBalancerStatus(
                ingress: loadBalancerVIPs.map { ip in core.v1.LoadBalancerIngress(ip: ip) }
            )
        )
    return core.v1.Service(
        metadata: meta.v1.ObjectMeta(
            name: name,
            namespace: namespace,
            resourceVersion: "1",
            uid: uid
        ),
        spec: core.v1.ServiceSpec(
            clusterIP: clusterIP,
            type: type
        ),
        status: status
    )
}

private func makeLogger() -> Logger {
    Logger(label: "test.service-status-reconciler")
}

// MARK: - VIPAllocator Tests

@Suite("VIPAllocator")
struct VIPAllocatorTests {

    @Test("basic allocation: first VIP is .200")
    func firstAllocation() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 250)
        let vip = allocator.allocate()
        #expect(vip == "192.168.100.200")
    }

    @Test("sequential allocation: second VIP is .201")
    func sequentialAllocation() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 250)
        _ = allocator.allocate()
        let second = allocator.allocate()
        #expect(second == "192.168.100.201")
    }

    @Test("released VIP is re-allocated")
    func releaseAndReallocate() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 200)
        let vip = allocator.allocate()
        #expect(vip == "192.168.100.200")

        allocator.release("192.168.100.200")
        let reallocated = allocator.allocate()
        #expect(reallocated == "192.168.100.200")
    }

    @Test("pool exhaustion: returns nil")
    func exhaustion() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 200)
        _ = allocator.allocate()  // .200 already allocated
        let overflow = allocator.allocate()  // pool exhausted
        #expect(overflow == nil)
    }

    @Test("isAllocated correctly returns allocation state")
    func isAllocatedCheck() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 250)
        #expect(!allocator.isAllocated("192.168.100.200"))
        _ = allocator.allocate()
        #expect(allocator.isAllocated("192.168.100.200"))
        allocator.release("192.168.100.200")
        #expect(!allocator.isAllocated("192.168.100.200"))
    }

    @Test("invalid subnet results in an empty pool")
    func invalidSubnet() {
        var allocator = VIPAllocator(subnet: "invalid", start: 200, end: 250)
        #expect(allocator.allocate() == nil)
    }

    @Test("start > end results in an empty pool")
    func invertedRange() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 250, end: 200)
        #expect(allocator.allocate() == nil)
    }
}

// MARK: - Stub: ControlledFakeK8sServiceClient

/// Stub that returns initial services from list and allows injecting arbitrary events into the watch stream.
/// Used to test onVIPsChanged: sends deletion and type-change events via watch.
private final class ControlledFakeK8sServiceClient: K8sServiceClient, @unchecked Sendable {
    let initialServices: [core.v1.Service]
    var resourceVersion: String

    private let _continuationLock = NSLock()
    private var _watchContinuation: AsyncThrowingStream<ServiceClientWatchEvent, Error>.Continuation?
    var watchContinuation: AsyncThrowingStream<ServiceClientWatchEvent, Error>.Continuation? {
        get { _continuationLock.withLock { _watchContinuation } }
        set { _continuationLock.withLock { _watchContinuation = newValue } }
    }

    init(services: [core.v1.Service] = [], resourceVersion: String = "1") {
        self.initialServices = services
        self.resourceVersion = resourceVersion
    }

    func listServices() async throws -> (services: [core.v1.Service], resourceVersion: String) {
        (initialServices, resourceVersion)
    }

    func watchServices(resourceVersion: String) async throws -> AsyncThrowingStream<ServiceClientWatchEvent, Error> {
        AsyncThrowingStream { continuation in
            self.watchContinuation = continuation
        }
    }

    func sendWatchEvent(_ event: ServiceClientWatchEvent) {
        watchContinuation?.yield(event)
    }
}

// MARK: - Stub: VIPCallbackRecorder

/// Recorder that captures the VIP sets passed to onVIPsChanged.
private final class VIPCallbackRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []

    var calls: [[String]] {
        lock.withLock { _calls }
    }

    func callback(_ vips: [String]) async {
        lock.withLock { _calls.append(vips.sorted()) }
    }
}

// MARK: - ServiceStatusReconciler Tests

@Suite("ServiceStatusReconciler")
struct ServiceStatusReconcilerTests {

    /// Verify that a type=LoadBalancer Service detected during relist triggers a PATCH.
    @Test("allocates a VIP and PATCHes a type=LoadBalancer Service")
    func patchesLoadBalancerService() async throws {
        let svc = makeService(name: "my-lb", uid: "uid-1", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest = FakeRawRestClient()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            logger: logger
        )

        let task = Task {
            await reconciler.run()
        }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if fakeRest.patchCalls.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        // Verify PATCH was called once
        #expect(fakeRest.patchCalls.count == 1)
        let call = fakeRest.patchCalls[0]
        #expect(call.path == "/api/v1/namespaces/default/services/my-lb/status")

        // Verify the body contains the VIP
        let status = call.body["status"] as? [String: Any]
        let lb = status?["loadBalancer"] as? [String: Any]
        let ingress = lb?["ingress"] as? [[String: Any]]
        #expect(ingress?.first?["ip"] as? String == "192.168.100.200")
    }

    /// Verify that a type=ClusterIP Service is not PATCHed.
    @Test("type=ClusterIP Service is skipped")
    func skipsClusterIPService() async throws {
        let svc = makeService(name: "my-clusterip", uid: "uid-2", type: "ClusterIP")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest = FakeRawRestClient()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            logger: logger
        )

        let task = Task { await reconciler.run() }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // Verify PATCH was not called
        #expect(fakeRest.patchCalls.isEmpty)
    }

    /// A Service that already has status set is not re-allocated (idempotent).
    @Test("does not PATCH a Service that already has status.loadBalancer.ingress set")
    func idempotentWhenStatusAlreadySet() async throws {
        let svc = makeService(
            name: "already-set",
            uid: "uid-3",
            type: "LoadBalancer",
            loadBalancerVIPs: ["192.168.100.200"]
        )
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest = FakeRawRestClient()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            logger: logger
        )

        let task = Task { await reconciler.run() }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // Status already set, so no additional PATCH is needed
        #expect(fakeRest.patchCalls.isEmpty)
    }

    /// Verify that different VIPs are allocated for multiple Services.
    @Test("different VIPs are allocated for multiple Services")
    func multiplePatchesWithDifferentVIPs() async throws {
        let svc1 = makeService(name: "svc-1", uid: "uid-a", type: "LoadBalancer")
        let svc2 = makeService(name: "svc-2", uid: "uid-b", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc1, svc2], resourceVersion: "1")
        let fakeRest = FakeRawRestClient()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            logger: logger
        )

        let task = Task { await reconciler.run() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if fakeRest.patchCalls.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        #expect(fakeRest.patchCalls.count == 2)

        // Verify the two allocated VIPs are distinct
        let vips = fakeRest.patchCalls.compactMap { call -> String? in
            let status = call.body["status"] as? [String: Any]
            let lb = status?["loadBalancer"] as? [String: Any]
            let ingress = lb?["ingress"] as? [[String: Any]]
            return ingress?.first?["ip"] as? String
        }
        #expect(vips.count == 2)
        #expect(Set(vips).count == 2, "the 2 VIPs must not be duplicates")
    }

    // MARK: - onVIPsChanged notification tests

    /// Verify that onVIPsChanged is called with the new VIP after allocation.
    @Test("onVIPsChanged is called with a set containing the new VIP after allocation")
    func onVIPsChangedCalledAfterAllocation() async throws {
        let svc = makeService(name: "lb-svc", uid: "uid-alloc", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest = FakeRawRestClient()
        let recorder = VIPCallbackRecorder()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if !recorder.calls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        // Callback must be invoked at least once after allocation and must contain the new VIP
        #expect(!recorder.calls.isEmpty, "onVIPsChanged was not called")
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.contains("192.168.100.200"), "allocated VIP is missing from the callback")
    }

    /// Verify that onVIPsChanged is called with the shrunken (empty) VIP set after Service deletion.
    @Test("onVIPsChanged is called with the released VIP set after Service deletion")
    func onVIPsChangedCalledAfterDeletion() async throws {
        let svc = makeService(name: "lb-del", uid: "uid-del", type: "LoadBalancer")
        let fakeClient = ControlledFakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest = FakeRawRestClient()
        let recorder = VIPCallbackRecorder()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }

        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if recorder.calls.count >= 1 && fakeClient.watchContinuation != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        // Send a deletion event via watch
        fakeClient.sendWatchEvent(.deleted(svc))

        while ContinuousClock().now < deadline {
            if recorder.calls.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        // Allocation callback + deletion callback must have been called at least twice
        #expect(recorder.calls.count >= 2, "callback after deletion was not called (call count: \(recorder.calls.count))")
        // The last callback should have an empty VIP set (the only Service was deleted)
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.isEmpty, "VIP set after deletion is not empty: \(lastCall)")
    }

    /// Verify that changing LoadBalancer to non-LoadBalancer releases the VIP and calls onVIPsChanged.
    @Test("onVIPsChanged is called with the released VIP set when changing from LoadBalancer to ClusterIP")
    func onVIPsChangedCalledAfterTypeChange() async throws {
        let lbSvc = makeService(name: "lb-type", uid: "uid-type", type: "LoadBalancer")
        let fakeClient = ControlledFakeK8sServiceClient(services: [lbSvc], resourceVersion: "1")
        let fakeRest = FakeRawRestClient()
        let recorder = VIPCallbackRecorder()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }

        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if recorder.calls.count >= 1 && fakeClient.watchContinuation != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        // Send a modified event via watch with type changed to ClusterIP
        let clusterIPSvc = makeService(name: "lb-type", uid: "uid-type", type: "ClusterIP")
        fakeClient.sendWatchEvent(.modified(clusterIPSvc))

        while ContinuousClock().now < deadline {
            if recorder.calls.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        // The callback after the type change should have an empty VIP set
        #expect(recorder.calls.count >= 2, "callback after type change was not called (call count: \(recorder.calls.count))")
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.isEmpty, "VIP set after type change is not empty: \(lastCall)")
    }

    /// Verify that VIP is returned to the pool when PATCH 409 retry limit is exceeded.
    @Test("VIP is returned to the pool when PATCH 409 retry limit is exceeded")
    func vipReturnedToPoolOnPatchRetryExhausted() async throws {
        // Stub that returns 409 more than maxRetries(5) times
        let fakeRest = FakeRawRestClient()
        fakeRest.patchStatusCode = 409

        let svc = makeService(name: "retry-svc", uid: "uid-retry", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let recorder = VIPCallbackRecorder()
        let logger = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 200,  // only one VIP in the pool
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if !recorder.calls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        // After retry limit exhaustion, onVIPsChanged must be called with an empty VIP set (released)
        #expect(!recorder.calls.isEmpty, "onVIPsChanged was never called")
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.isEmpty, "VIP was not released after retry exhaustion: \(lastCall)")
    }
}
