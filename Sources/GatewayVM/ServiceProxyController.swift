import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - ServiceProxyController

/// Orchestrator that starts the Service + EndpointSlice watch loops and reconciles
/// ProxyReconciler (nft) and DnsZoneReconciler (CoreDNS hosts) on every change.
///
/// Startup flow:
///   1. Run ServiceInformer and EndpointSliceInformer as child tasks.
///   2. Select across both informer event streams to detect changes.
///   3. On each change, fetch both snapshots and call proxyReconciler / dnsZoneReconciler.
///   4. Run an initial reconcile after the first relist completes to establish rules.
///
/// Multi-node fan-out (ADR-0023 D-5):
///   One set of informers per cluster. The generated nft ruleset is applied concurrently to N gateways.
///   DNS zone is applied once per cluster (using the first gateway), since CoreDNS is a single instance.
///
/// Cancellation: child tasks exit via Task cancellation propagation.
public actor ServiceProxyController {

    // MARK: - Dependencies

    private let serviceInformer: ServiceInformer
    private let endpointSliceInformer: EndpointSliceInformer
    private let proxyReconciler: ProxyReconciler
    private let dnsZoneReconciler: DnsZoneReconciler
    private let logger: Logger

    // MARK: - AsyncStream handles (for event notification)

    private let serviceStream: AsyncStream<ServiceWatchEvent>
    private let endpointSliceStream: AsyncStream<EndpointSliceWatchEvent>

    // MARK: - init

    /// - Parameters:
    ///   - serviceClient: K8s Service API client
    ///   - endpointSliceClient: K8s EndpointSlice API client
    ///   - gatewayControls: Targets for nft ruleset application (GatewayVM per node).
    ///     nft is fan-out concurrently to all gateways. DNS zone goes to the first element only (CoreDNS is one instance).
    ///     A convenience init accepting a single gateway is provided for backward compatibility.
    ///   - clusterDNS: ClusterIP of the cluster DNS (default: `10.96.0.10`)
    ///   - coreDNSIP: Fixed IP of the CoreDNS static pod (podSubnet .4)
    ///   - clusterDomain: DNS domain (default: `cluster.local`)
    ///   - logger: Logger
    public init(
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        gatewayControls: [any GatewayControl],
        clusterDNS: String = "10.96.0.10",
        coreDNSIP: String,
        clusterDomain: String = "cluster.local",
        logger: Logger
    ) {
        var svcContinuation: AsyncStream<ServiceWatchEvent>.Continuation!
        let svcStream = AsyncStream<ServiceWatchEvent> { svcContinuation = $0 }

        var epsContinuation: AsyncStream<EndpointSliceWatchEvent>.Continuation!
        let epsStream = AsyncStream<EndpointSliceWatchEvent> { epsContinuation = $0 }

        self.serviceStream = svcStream
        self.endpointSliceStream = epsStream

        self.serviceInformer = ServiceInformer(
            serviceClient: serviceClient,
            logger: logger,
            eventContinuation: svcContinuation
        )
        self.endpointSliceInformer = EndpointSliceInformer(
            endpointSliceClient: endpointSliceClient,
            logger: logger,
            eventContinuation: epsContinuation
        )
        self.proxyReconciler = ProxyReconciler(
            gatewayControls: gatewayControls,
            clusterDNS: clusterDNS,
            coreDNSIP: coreDNSIP,
            logger: logger
        )
        // DNS zone uses only the first gateway since CoreDNS is a single instance.
        // If there are zero gateways, fall back to NoopGatewayControl (backward compatibility).
        self.dnsZoneReconciler = DnsZoneReconciler(
            gatewayControl: gatewayControls.first ?? NoopGatewayControl(),
            clusterDomain: clusterDomain,
            logger: logger
        )
        self.logger = logger
    }

    /// Backward-compatible convenience initializer accepting a single GatewayControl.
    public init(
        serviceClient: any K8sServiceClient,
        endpointSliceClient: any K8sEndpointSliceClient,
        gatewayControl: any GatewayControl,
        clusterDNS: String = "10.96.0.10",
        coreDNSIP: String,
        clusterDomain: String = "cluster.local",
        logger: Logger
    ) {
        self.init(
            serviceClient: serviceClient,
            endpointSliceClient: endpointSliceClient,
            gatewayControls: [gatewayControl],
            clusterDNS: clusterDNS,
            coreDNSIP: coreDNSIP,
            clusterDomain: clusterDomain,
            logger: logger
        )
    }

    // MARK: - run

    /// Starts the control loop. Runs until the Task is cancelled.
    ///
    /// - Launches informer run loops as concurrent child tasks.
    /// - Reconciles from both snapshots when either a Service or EndpointSlice event arrives.
    public func run() async {
        logger.info("ServiceProxyController: starting")

        await withTaskGroup(of: Void.self) { group in
            // Child task 1: ServiceInformer
            group.addTask { [self] in
                await serviceInformer.run()
            }
            // Child task 2: EndpointSliceInformer
            group.addTask { [self] in
                await endpointSliceInformer.run()
            }
            // Child task 3: event-driven reconcile loop
            group.addTask { [self] in
                await reconcileLoop()
            }
        }

        logger.info("ServiceProxyController: stopped")
    }

    // MARK: - Private

    /// Reconciles whenever either Services or EndpointSlices change.
    /// Instead of merging AsyncStreams, subscribes to both streams via async tasks and
    /// notifies a shared channel.
    ///
    /// debounce/coalesce: upon receiving a trigger, opens a 500ms drain window (sleep)
    /// during which additional triggers are batched into a single reconcileOnce call.
    ///
    /// Drop-prevention mechanism:
    ///   - triggerStream acts as a buffered queue (AsyncStream).
    ///   - Triggers yielded during sleep are accumulated in the buffer.
    ///   - After reconcileOnce completes, the next for-await iteration processes buffered triggers
    ///     in order, guaranteeing convergence to the final state.
    ///   - Multiple consecutive triggers are consumed together within the sleep window (the first
    ///     trigger starts the sleep; further triggers during sleep remain for subsequent for-await
    ///     iterations). Those iterations also sleep + reconcile, so duplicate reconciles may occur,
    ///     but ProxyReconciler's idempotency skip suppresses actual gRPC execs.
    private func reconcileLoop() async {
        // Trigger stream that unifies Service and EndpointSlice events.
        // bufferingNewest(1): multiple triggers arriving during sleep are compressed to the latest one.
        // This allows consecutive triggers within the sleep window to be handled in a single reconcile.
        var triggerContinuation: AsyncStream<Void>.Continuation!
        let triggerStream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { triggerContinuation = $0 }

        // Sub-task: converts Service events into triggers.
        let svcTask = Task { [self] in
            for await _ in serviceStream {
                triggerContinuation.yield(())
                if Task.isCancelled { break }
            }
            triggerContinuation.finish()
        }

        // Sub-task: converts EndpointSlice events into triggers.
        let epsTask = Task { [self] in
            for await _ in endpointSliceStream {
                triggerContinuation.yield(())
                if Task.isCancelled { break }
            }
            // Don't close the trigger when one stream finishes; the other may still be running.
        }

        defer {
            svcTask.cancel()
            epsTask.cancel()
        }

        // On each trigger, wait 500ms to drain consecutive triggers, then run reconcileOnce once
        // to converge to the latest snapshot.
        // ProxyReconciler's idempotency skip means duplicate reconciles caused by drained triggers
        // do not produce actual gRPC execs when nothing has changed.
        for await _ in triggerStream {
            if Task.isCancelled { break }

            // Drain window: additional triggers arriving during the 500ms sleep are buffered
            // and not consumed in this iteration.
            // → Run reconcileOnce once after sleep to converge to the latest state.
            try? await Task.sleep(for: .milliseconds(500))

            if Task.isCancelled { break }
            await reconcileOnce()

            // Remaining buffered triggers are processed by subsequent for-await iterations,
            // each of which also performs sleep + reconcileOnce.
            // With idempotency skip active, reconciles with no state change do not generate gRPC execs.
        }
    }

    private func reconcileOnce() async {
        let services = await serviceInformer.snapshot()
        let slices = await endpointSliceInformer.snapshot()
        logger.debug("ServiceProxyController: running reconcile",
                     metadata: [
                         "services": .stringConvertible(services.count),
                         "slices": .stringConvertible(slices.count),
                     ])
        await proxyReconciler.reconcile(services: services, endpointSlices: slices)
        await dnsZoneReconciler.reconcile(services: services, endpointSlices: slices)
    }
}
