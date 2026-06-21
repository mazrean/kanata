# ADR-0024 — Ingress Implementation (Ingress Controller + LoadBalancer VIP + host port-forward)

- Status: Accepted (2026-06-21 implementation complete)
- Date: 2026-06-21
- Deciders: mazrean
- Related: ADR-0005 (gateway VM networking), ADR-0011 (gateway netns), ADR-0021 (multi-cluster), ADR-0023 (virtual multi-node)

## Context

We want to use HTTP(S) Ingress in kubeapplet. However, the following constraints apply.

1. **No cloud LB and no cloud controller manager**. Nobody writes back `status.loadBalancer.ingress` on
   `type=LoadBalancer` Services, so Ingress Controllers cannot look up a Service's external IP.
2. **ValidatingWebhookConfiguration CA validation is not implemented**. ingress-nginx requires an admission
   webhook and therefore cannot be used. We need to choose an Ingress Controller that does not need a webhook.
3. **Direct TCP reachability from the macOS host to VM IPs is unconfirmed**. The L2 segment provided by `vmnet`
   is confined within the pod-host process; direct reachability from other host processes to VM IPs is not guaranteed.
4. **Automatic DNS resolution is out of scope**. As with kind, we will not provide automatic FQDN resolution for
   Ingress (automatic `/etc/hosts` editing, nip.io, or auto-registration into the cluster DNS) at this time.
   Rationale: having a resident daemon rewrite `/etc/hosts` is often unwanted, and external dependency on nip.io
   is problematic in offline development environments. Manual hosts editing, Host header specification,
   and direct EXTERNAL-IP access are sufficient workarounds.

## Decision

### A1 — Run the Ingress Controller as a Pod (Traefik selected)

**Selected: Traefik**, deployed inside the cluster as `Deployment + Service(type=LoadBalancer)`.

- ingress-nginx requires `ValidatingWebhookConfiguration`, ruled out by constraint 2.
  Traefik has no webhook and can be deployed as-is in the current kubeapplet state.
- `hostPort` / `hostNetwork` are not used.
  Instead, two external-reachability paths are provided: B1 (VIP) and B2 (host port-forward).
- Traefik identifies Ingress resources via the `kubernetes.io/ingress.class` annotation or `IngressClass` resource.
  Ingress routing rules and TLS termination are delegated to Traefik's standard features.

### B1 — LoadBalancer VIP via L2 ARP

Assign a **VIP from within the podSubnet** to `type=LoadBalancer` Services.

#### IP Plan (within a single /24 per cluster)

| Last octet | Purpose |
|---|---|
| `.1` | host bridge (vmnet) |
| `.2` | apiserver static pod |
| `.3` | etcd static pod |
| `.4` | CoreDNS static pod (ADR-0016) |
| `.5` through `.5+N-1` | Gateway VM IPs for N nodes (ADR-0023 D-3: control-plane=.5, worker=.6, .7, ...) |
| `.5+N` through `.199` | Dynamic pod IP pool (reduced from the previous .6–.199 range in ADR-0023) |
| `.200` through `.250` | LoadBalancer VIP pool (51 addresses) |

The default VIP pool range (`.200`–`.250`) is configurable per-cluster via `ClusterDescriptor.loadBalancerVIPStart/End`.
If the field is absent in an existing cluster.json, the default values are used (backward-compatible).

#### VIP Assignment: ServiceStatusReconciler (cloud controller equivalent)

Handled by `Sources/GatewayVM/ServiceStatusReconciler.swift`.

- Subscribes to `ServiceInformer` events (`added` / `modified` / `deleted`).
- Detects `type=LoadBalancer` Services with `status.loadBalancer.ingress` unset
  and allocates an unused VIP from `VIPAllocator`.
- Retrieves `resourceVersion` via `GET /api/v1/namespaces/<ns>/services/<name>`,
  then writes back `status.loadBalancer.ingress[0].ip` via
  `PATCH /api/v1/namespaces/<ns>/services/<name>/status` (`application/strategic-merge-patch+json`).
  409 Conflicts are retried up to 5 times (following the NodeController pattern).
- On Service deletion, returns the VIP to the pool via `VIPAllocator.release`.
- Notifies the caller via an `onVIPsChanged` callback whenever the VIP set changes.
  The wiring side (C1) passes `GatewayVM.applyVirtualIPs`, which drives ip addr add/del on the control-plane gateway.

#### VIP Allocator: VIPAllocator

`Sources/GatewayVM/VIPAllocator.swift`. A struct held internally by the `ServiceStatusReconciler` actor,
providing O(1) allocation and release using a `Set<String>`. The calling actor guarantees mutual exclusion.

#### VIP Assignment to NIC: GatewayVM.applyVirtualIPs

Handled by `applyVirtualIPs(_ vips: [String])` in `Sources/GatewayVM/GatewayVM.swift`.

- **VIPs are consolidated on the control-plane gateway (nodeIndex=0, `.5`) only**.
  Multiple gateways holding the same IP would cause L2 ARP conflicts.
- Diff application: compare the `appliedVIPs` set with the new VIP set, first apply `ip addr del <VIP>/32 dev eth0`
  for removals, then `ip addr add <VIP>/32 dev eth0` for additions. Skip (no-op) if the sets are identical.
- **nft DNAT is fanned out to all gateways** (reusing the existing `ProxyReconciler` / ADR-0023 D-5 mechanism).
  `ProxyReconciler.buildNftRuleset` reads `status.loadBalancer.ingress[].ip` as the VIP and generates
  `ip daddr <VIP> <proto> dport <svcPort> ct state new dnat to <ep>:<targetPort>`
  for each port of a LoadBalancer Service. Skipped when VIP is not yet set;
  picked up on the next reconcile once VIP is assigned.

### B2 — Host Port-Forward (equivalent to kind's extraPortMappings)

A feature to map a host-side port to a NodePort via `nodes[].extraPortMappings` in `cluster.yaml`.
Positioned as a **safety net for the unconfirmed host→VIP direct reachability of B1 alone**.

#### cluster.yaml Format

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # NodePort number
        hostPort: 8080         # port on the macOS host
        protocol: TCP          # default: TCP (UDP/SCTP not supported)
        listenAddress: 127.0.0.1   # default: 127.0.0.1
  - role: worker
```

`containerPort` is interpreted as the Service's `nodePort` number.
Default `listenAddress` is `127.0.0.1` (unprivileged and isolated from other hosts).
Users may specify `0.0.0.0` to listen on all interfaces.

`ExtraPortMapping` is defined in `Sources/ClusterManager/ExtraPortMapping.swift`.
Persisted in `ClusterDescriptor` as `NodeDescriptor.extraPortMappings` (existing cluster.json defaults to empty array for backward compatibility).

#### HostPortProxy

Implemented in `Sources/kanata/Proxy/HostPortProxy.swift`. Uses the same exec-based relay pattern as `APIServerProxy`.

Per-connection behavior:

1. Accept a connection on the socket listening on `hostPort`.
2. Look up on-demand the Service with a `nodePort` matching `containerPort` via `serviceClient.listServices()`.
3. Retrieve the `EndpointSlice` for that Service via `endpointSliceClient.listEndpointSlices()` and collect Ready IPv4 endpoint addresses.
4. Resolve pod IP → pod UID via `findPodUID(byPodIP:)`.
5. Resolve pod IP → first app container name via `findContainerName(byPodIP:)`.
6. Start `/run/kanata/bin/kanata-probe portforward --host 127.0.0.1 --port <targetPort>` via `execRunner.startExec(podUID:params:)`,
   then relay bidirectionally via `relayViaExec`.

Since the exec tunnel connects to the loopback inside the VM (`127.0.0.1:targetPort`),
**this path has no dependency on direct TCP reachability from host to VM IP**.
Uses the same `DispatchSource`-based non-blocking I/O + `withTaskGroup` bidirectional relay as `APIServerProxy`.

UDP / SCTP are not supported via exec-based tunnel and are skipped.
Endpoint resolution is on-demand per connection, introducing per-connection latency
(deliberately simple to avoid coupling to a resident informer).

### DNS Resolution Is Out of Scope

No mechanism is provided for automatically resolving Ingress FQDNs. See Context §4 for rationale.

Users may use any of the following:

| Method | Example |
|---|---|
| `curl -H 'Host: example.com' http://<EXTERNAL-IP>/` | Direct Host header specification |
| Manual entry in `/etc/hosts` | `192.168.210.200 example.com` |
| `extraPortMappings` + localhost access | `http://127.0.0.1:8080/` (via B2) |

## Implementation Component Map

| Component | File | Owner |
|---|---|---|
| VIP allocator | `Sources/GatewayVM/VIPAllocator.swift` | B1 VIPAllocator |
| Cloud controller equivalent (VIP allocation + write-back) | `Sources/GatewayVM/ServiceStatusReconciler.swift` | B1 ServiceStatusReconciler |
| VIP assignment to gateway NIC (ip addr add/del) | `Sources/GatewayVM/GatewayVM.swift` `applyVirtualIPs` | B1 VIP-NIC |
| nft DNAT rule generation (including VIP) | `Sources/GatewayVM/ProxyReconciler.swift` | Extend existing ProxyReconciler |
| Host port-forward proxy | `Sources/kanata/Proxy/HostPortProxy.swift` | B2 HostPortProxy |
| extraPortMappings type definition | `Sources/ClusterManager/ExtraPortMapping.swift` | ExtraPortMapping |
| cluster.yaml parser (extraPortMappings extension) | `Sources/ClusterManager/ClusterConfig.swift` | ClusterConfigParser |
| Node metadata persistence (extraPortMappings added) | `Sources/ClusterManager/ClusterDescriptor.swift` | NodeDescriptor |
| VIP pool derivation helper | `Sources/ClusterManager/ClusterPaths.swift` | ClusterPaths |
| Cluster creation CLI | `Sources/kanata/Commands/CreateCluster.swift` | create cluster --config |

## Consequences

### Positive

- Using Traefik works around the webhook-not-implemented constraint while allowing standard Kubernetes Ingress resources to be used as-is.
- B2 (host port-forward) ensures a reliable communication path even when host→VM IP direct reachability is unconfirmed.
- Adopting the same format as kind's `extraPortMappings` means existing kind configs can be reused almost unchanged.
- Separating VIP allocation and nft DNAT generation allows the ADR-0023 D-5 fan-out mechanism (same ruleset to all gateways) to continue as-is.

### Negative

- **Host → VIP direct reachability (B1 standalone external access) is unverified**. Whether traffic from outside the vmnet L2 segment can reach the `.200`–`.250` range on real hardware is unconfirmed. The exec relay in B2 is the reliable alternative path.
- **VIPs are consolidated on the control-plane gateway, making it a SPOF**. All VIPs go down if the control-plane gateway stops.
  VIP distribution across multiple gateways (BGP / VRRP, etc.) is out of scope.
- `HostPortProxy`'s endpoint resolution is on-demand list. Each connection triggers a list call to the Kubernetes API;
  this may cause latency issues under high connection frequency. A future improvement is switching to a resident informer cache.
- `ServiceStatusReconciler.reconcileDeleted` is not `async`, so it fires asynchronously via `Task { await callback?(vips) }`.
  `applyVirtualIPs` is actor-idempotent so this is safe, but gateway VIP removal may lag by one event-loop tick immediately after deletion.
- UDP / SCTP `extraPortMappings` are not supported by B2 (exec-based tunnel is TCP only). A separate approach (UDP port-forward) will be needed in the future if UDP is required.

### Unresolved Risks

- Mappings are only active for the node on which the Traefik Deployment is scheduled via `extraPortMappings`.
  In a multi-node configuration where Traefik is scheduled on a worker node but the worker's
  `extraPortMappings` are not configured, the B2 path will not work (the user must configure it).
- The boundary between the VIP pool (.200–.250) and the pod IP pool (.5+N–.199) is controlled by
  `ClusterDescriptor.loadBalancerVIPStart`, but as node count increases, the gateway IP (.5+N-1)
  and the lower end of the pod IP pool draw closer together.
  Clusters exceeding the node count limit (~10–20 nodes from an IP plan perspective) will need to
  manually adjust `loadBalancerVIPStart` or revisit the IP plan.

## Alternatives (Rejected)

### ingress-nginx

Requires `ValidatingWebhookConfiguration`; webhook CA validation is not implemented in kubeapplet. Rejected.

### hostNetwork / hostPort to have the container listen directly

Using `hostNetwork: true` or `hostPort` would allow the host-side port to be listened on directly without B2.
However, "Pod sharing the host's network namespace" is a feature kubeapplet does not support.
A future implementation candidate, but rejected for now.

### Securing direct host-to-VM-IP reachability

If the macOS host could reach the `.200`–`.250` range in a `vmnet` + `NATNetworkInterface` configuration,
B1 alone would provide external reachability. How macOS vmnet handles host ↔ guest L3 routing is unconfirmed.
B2 is provided as a safety net complementing B1; confirming host reachability is deferred to a future task.
