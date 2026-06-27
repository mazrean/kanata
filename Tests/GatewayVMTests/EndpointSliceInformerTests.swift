// EndpointSliceInformerTests — Unit tests for EndpointSliceInformer
//
// Focus: verify that snapshot() returns the latest poll result immediately after
// listEndpointSlices() completes, even when the snapshot is read concurrently
// with event emission (the "cache-before-events" invariant introduced to fix the
// per-pod DNS timing race in H1).

import Foundation
import Logging
import Testing

@testable import GatewayVM

// MARK: - FakeEndpointSliceClient

/// Fake client that returns a configurable sequence of slice lists.
actor FakeEndpointSliceClient: K8sEndpointSliceClient {
    private var responses: [[RawEndpointSlice]]

    init(responses: [[RawEndpointSlice]] = [[]]) {
        self.responses = responses
    }

    func listEndpointSlices() async throws -> (slices: [RawEndpointSlice], resourceVersion: String) {
        guard !responses.isEmpty else { return ([], "") }
        let slices = responses.removeFirst()
        return (slices, "rv")
    }
}

// MARK: - Helpers

private func makeSlice(
    uid: String,
    namespace: String = "default",
    serviceName: String = "web",
    hostname: String? = nil,
    ip: String = "10.0.0.1",
    ready: Bool = true
) -> RawEndpointSlice {
    RawEndpointSlice(
        metadata: RawEndpointSliceMeta(
            namespace: namespace,
            uid: uid,
            resourceVersion: "rv-\(uid)",
            labels: ["kubernetes.io/service-name": serviceName]
        ),
        addressType: "IPv4",
        endpoints: [
            RawEndpoint(
                addresses: [ip],
                conditions: RawEndpointConditions(ready: ready),
                hostname: hostname
            )
        ]
    )
}

// MARK: - EndpointSliceInformerTests

@Suite("EndpointSliceInformer")
struct EndpointSliceInformerTests {

    // MARK: snapshot() reflects latest poll result

    @Test("snapshot() is empty before first poll")
    func testSnapshotEmptyBeforeFirstPoll() async throws {
        var cont: AsyncStream<EndpointSliceWatchEvent>.Continuation!
        _ = AsyncStream<EndpointSliceWatchEvent> { cont = $0 }
        let informer = EndpointSliceInformer(
            endpointSliceClient: FakeEndpointSliceClient(responses: []),
            logger: Logger(label: "test"),
            eventContinuation: cont
        )
        let snap = await informer.snapshot()
        #expect(snap.isEmpty, "snapshot must be empty before first poll")
    }

    // MARK: - cache-before-events invariant

    /// Verify that when an "added" event fires, snapshot() already reflects
    /// the new slice. This was broken before the fix: cache = newCache ran
    /// AFTER event emission, so a concurrent snapshot() call (e.g. from a
    /// Service event that triggered reconcile during the same debounce window)
    /// would see stale (empty) data.
    @Test("snapshot contains added slice with hostname when added event fires")
    func testSnapshotContainsAddedSliceImmediately() async throws {
        let slice = makeSlice(uid: "uid-1", hostname: "web-0", ip: "192.168.100.9")
        let client = FakeEndpointSliceClient(responses: [[slice]])

        var cont: AsyncStream<EndpointSliceWatchEvent>.Continuation!
        let stream = AsyncStream<EndpointSliceWatchEvent> { cont = $0 }

        let informer = EndpointSliceInformer(
            endpointSliceClient: client,
            logger: Logger(label: "test"),
            eventContinuation: cont,
            pollInterval: .milliseconds(10)
        )

        // Run informer in background; collect first event and snapshot.
        let runTask = Task { await informer.run() }
        defer { runTask.cancel() }

        // Await the first event from the stream.
        var firstEvent: EndpointSliceWatchEvent?
        for await event in stream {
            firstEvent = event
            break
        }

        // Read snapshot synchronously after event observed.
        let snap = await informer.snapshot()

        // The event must be .added.
        guard case .added(let added) = firstEvent else {
            Issue.record("expected .added event; got \(String(describing: firstEvent))")
            return
        }
        #expect(added.metadata.uid == "uid-1", "event uid must match")

        // --- Key invariant ---
        // snapshot() must already contain the slice when the event fires.
        #expect(snap["uid-1"] != nil, "snapshot must contain added slice when event fires")
        let hn = snap["uid-1"]?.endpoints.first?.hostname
        #expect(hn == "web-0", "snapshot hostname must be 'web-0'; got \(hn ?? "nil")")
    }

    /// Verify that when a "modified" event fires (hostname added to existing slice),
    /// snapshot() already reflects the updated hostname. This is the exact race that
    /// caused per-pod DNS (web-0.web.ns.svc.cluster.local) to return NXDOMAIN when
    /// a Service event triggered reconcile before the EPS cache update.
    @Test("snapshot contains updated hostname in modified slice when modified event fires")
    func testSnapshotContainsUpdatedHostnameOnModified() async throws {
        let sliceNoHostname = makeSlice(uid: "uid-2", hostname: nil, ip: "192.168.100.10")
        let sliceWithHostname = makeSlice(uid: "uid-2", hostname: "web-1", ip: "192.168.100.10")

        let client = FakeEndpointSliceClient(responses: [[sliceNoHostname], [sliceWithHostname]])

        var cont: AsyncStream<EndpointSliceWatchEvent>.Continuation!
        let stream = AsyncStream<EndpointSliceWatchEvent> { cont = $0 }

        let informer = EndpointSliceInformer(
            endpointSliceClient: client,
            logger: Logger(label: "test"),
            eventContinuation: cont,
            pollInterval: .milliseconds(10)
        )

        let runTask = Task { await informer.run() }
        defer { runTask.cancel() }

        // Collect events until we see a .modified one.
        var snapAfterModified: [String: RawEndpointSlice] = [:]
        var sawModified = false
        for await event in stream {
            if case .modified = event {
                snapAfterModified = await informer.snapshot()
                sawModified = true
                break
            }
        }

        #expect(sawModified, "must see a .modified event")

        // --- Key invariant ---
        let hn = snapAfterModified["uid-2"]?.endpoints.first?.hostname
        #expect(
            hn == "web-1",
            "snapshot hostname must be 'web-1' when modified event fires; got \(hn ?? "nil")")
    }

    /// Verify that when a "deleted" event fires, snapshot() already has the slice removed.
    @Test("snapshot does not contain deleted slice when deleted event fires")
    func testSnapshotDoesNotContainDeletedSlice() async throws {
        let slice = makeSlice(uid: "uid-3", hostname: "web-2", ip: "192.168.100.11")
        let client = FakeEndpointSliceClient(responses: [[slice], []])

        var cont: AsyncStream<EndpointSliceWatchEvent>.Continuation!
        let stream = AsyncStream<EndpointSliceWatchEvent> { cont = $0 }

        let informer = EndpointSliceInformer(
            endpointSliceClient: client,
            logger: Logger(label: "test"),
            eventContinuation: cont,
            pollInterval: .milliseconds(10)
        )

        let runTask = Task { await informer.run() }
        defer { runTask.cancel() }

        var snapAfterDeleted: [String: RawEndpointSlice] = [:]
        var sawDeleted = false
        for await event in stream {
            if case .deleted = event {
                snapAfterDeleted = await informer.snapshot()
                sawDeleted = true
                break
            }
        }

        #expect(sawDeleted, "must see a .deleted event")

        // --- Key invariant ---
        #expect(
            snapAfterDeleted["uid-3"] == nil,
            "deleted slice must be absent from snapshot when deleted event fires")
    }
}
