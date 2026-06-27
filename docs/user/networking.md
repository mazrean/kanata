# Networking

## How do I access my app from my Mac?

There are three ways, from simplest to most setup.

**NodePort and LoadBalancer Services — automatic (recommended).** kanata automatically binds every NodePort and LoadBalancer Service's nodePort on the Mac host. Nothing to configure:

```bash
# A Service with nodePort: 30080 is reachable immediately:
curl http://localhost:30080
```

The binding updates within seconds of Service creation or deletion.

**`kubectl port-forward` — ad-hoc access for any Service.** Works with ClusterIP, NodePort, and LoadBalancer Services, and lets you choose any local port:

```bash
kubectl --context kanata-dev port-forward svc/<name> 8080:80
# open http://localhost:8080
```

The tunnel stays up as long as the `kubectl` process runs. For most dev/test workflows this is all you need.

**`extraPortMappings` — stable host port.** If you want a host port that persists without a running `kubectl` process, use `extraPortMappings` — see [Advanced: extraPortMappings](#advanced-extraportmappings).

---

## ClusterIP

ClusterIP Services work transparently. Any Pod can reach a Service by its ClusterIP or by DNS name — no extra configuration is required.

```bash
# Both of these work from inside a Pod
curl http://10.96.0.100:8080
curl http://my-service.default.svc.cluster.local:8080
```

Only Ready endpoints receive traffic. Load is distributed across all healthy Pods backing the Service.

---

## NodePort

NodePort Services are fully supported. The assigned nodePort is automatically reachable at `localhost:<nodePort>` on the Mac host — no extra steps needed. For a different local port, use `kubectl port-forward`. For a stable binding that survives `kubectl` restarts, see [Advanced: extraPortMappings](#advanced-extraportmappings).

---

## LoadBalancer

`type: LoadBalancer` Services are supported. kanata automatically assigns a VIP from the `.200`–`.250` pool of the cluster's subnet and writes it to `status.loadBalancer.ingress[].ip`.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: my-app
spec:
  type: LoadBalancer
  selector:
    app: my-app
  ports:
    - port: 80
      targetPort: 8080
```

```bash
kubectl --context kanata-dev get svc my-app
# NAME     TYPE           CLUSTER-IP    EXTERNAL-IP       PORT(S)        AGE
# my-app   LoadBalancer   10.96.4.21    192.168.100.201   80:31234/TCP   10s
```

The assigned NodePort is automatically reachable at `localhost:<nodePort>`. The VIP (`EXTERNAL-IP`) is reachable from other Pods but **not from the macOS host**. For a different local port, use `kubectl port-forward svc/my-app 8080:80`.

---

## Ingress

Standard `networking.k8s.io/v1` Ingress resources work, but **kanata does not bundle an Ingress controller**. You deploy your own.

A tested approach:

1. Deploy an Ingress controller (e.g. Traefik) as a `type: LoadBalancer` Service — it receives a VIP automatically.
2. Expose the controller to the host via `extraPortMappings` (ports 80 and 443). Pin static `nodePort` values on the controller's Service spec so you can set matching `containerPort` values in the cluster config. See [Advanced: extraPortMappings](#advanced-extraportmappings) for the full pattern.
3. Create standard Ingress objects; the controller routes requests to the correct backend Services.

Example cluster config (HTTP + HTTPS):

```yaml
# cluster.yaml — expose the Ingress controller to the host
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # pinned nodePort for HTTP
        hostPort: 80
      - containerPort: 30443   # pinned nodePort for HTTPS
        hostPort: 443
```

After this, `http://localhost` on the Mac reaches the Ingress controller, which routes by host/path rules.

> **Note**: DNS name resolution for `*.example.com` → `127.0.0.1` is outside kanata's scope. Use `/etc/hosts` entries or a local DNS tool such as `dnsmasq` on the Mac for that.

---

## Cluster DNS

CoreDNS is deployed automatically as part of the control plane. Pods resolve cluster names via the `kube-dns` ClusterIP at `10.96.0.10`.

The following forms all work from inside a Pod:

- `<service>.<namespace>.svc.cluster.local` — full form
- `<service>.<namespace>` — short form (via `ndots:5` search domain expansion)
- `<service>` — if the calling Pod is in the same namespace

External hostnames also resolve: CoreDNS forwards non-cluster queries to the Mac's active DNS resolvers, with `1.1.1.1` and `8.8.8.8` as sequential fallbacks.

```bash
curl https://api.example.com   # works from inside a Pod
```

### Split-horizon VPN and DNS

Split-horizon VPN configurations route DNS queries through an internal resolver that returns `REFUSED` for public (non-corporate) names. Because CoreDNS forwards unresolved queries to the Mac's active DNS resolvers, any domain the VPN resolver refuses will also fail to resolve inside Pods.

**What is affected**: external hostname resolution from Pods (e.g. `curl https://api.example.com`). Image pulls and direct IP connections are unaffected.

**Workarounds**:
- Use an IP address instead of a hostname in your Pod specs or ConfigMaps.
- Disconnect the VPN while running workloads that need public DNS.
- Configure your VPN client to exclude kanata's cluster subnet from its resolver policy (consult your VPN vendor's documentation).

---

## Advanced: extraPortMappings

`extraPortMappings` wires a port on `127.0.0.1` (or a custom `listenAddress`) directly to a node port at cluster-creation time. Use this when you need a host port that stays up without a running `kubectl` process.

**Important**: mappings are read **only at `kanata create cluster` time**. To change them you must delete and recreate the cluster.

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # must match the Service's pinned nodePort
        hostPort: 8080         # port on your Mac; listenAddress defaults to 127.0.0.1
```

Pin a static `nodePort` in your Service so you know the value in advance:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: my-app
spec:
  type: NodePort
  selector:
    app: my-app
  ports:
    - port: 80
      targetPort: 8080
      nodePort: 30080   # pin this to match containerPort above
```

```bash
kanata create cluster dev --config cluster.yaml
# After the cluster is ready, http://localhost:8080 reaches my-app.
```

For the full field reference see [Configuration](configuration.md#clusteryaml-format).

---

## Limitations

| Area | Behavior |
|---|---|
| Pod IP reachability | Pod IPs are not directly reachable from the macOS host. Use `localhost:<nodePort>` (for NodePort/LoadBalancer Services) or `kubectl port-forward` instead. |
| External egress | Pods can reach external hosts by hostname and by IP (NAT). Image pulls are unaffected. If you are on a split-horizon VPN, see [Split-horizon VPN and DNS](#split-horizon-vpn-and-dns). |
| NetworkPolicy | NetworkPolicy objects are accepted but **not enforced** — no traffic is filtered regardless of policy rules. **Do not rely on NetworkPolicy for security testing.** |
| headless Service (`clusterIP: None`) | Not supported. |
| ExternalName Service | Not supported. |
| sessionAffinity | Not supported. |
| topology-aware routing | Not supported. |

---

## Related documents

- [Getting Started](getting-started.md) — first cluster in five minutes
- [Configuration](configuration.md) — cluster.yaml reference, multi-node setup, extraPortMappings details
- [Operations](operations.md) — logs, launchd start/stop/restart
- [Troubleshooting](troubleshooting.md) — common failures
