# Networking

This document covers how to reach services running in a kanata cluster from your Mac, and describes the cluster networking model.

---

## Reaching services from your Mac

There are two ways to access a running Service or Pod from your macOS host. Pod IPs are local
to the Mac and not directly reachable from the host.

### Quick comparison

| Method | When to use | Setup |
|---|---|---|
| `kubectl port-forward` | Ad-hoc dev/test access | No prior setup; works on any existing cluster |
| `extraPortMappings` | Stable host port (browser, non-kubectl tools) | Must be declared **at cluster-create time** |

---

### Option 1 — `kubectl port-forward`

For quick, ad-hoc access to any running Service or Pod:

```bash
kubectl --context kanata-dev port-forward svc/<name> 8080:80
# then open http://localhost:8080
```

The tunnel runs as long as the `kubectl` process is alive. No cluster config changes are needed.

---

### Option 2 — `extraPortMappings` (stable host port)

`extraPortMappings` wires a port on `127.0.0.1` (or a custom `listenAddress`) directly to a
node's port at cluster-creation time. Use this when you want a host port that stays up without
a running `kubectl` process — for example, a local browser hitting `http://localhost:8080`.

**Key constraints:**

- `extraPortMappings` is read **only at `kanata create cluster` time**. To add or change a
  mapping on an existing cluster you must delete and recreate it.
- The mapping is **per-node**: place `extraPortMappings` under each `nodes[]` entry that should
  expose the port.
- `listenAddress` defaults to `127.0.0.1` — the port is only reachable from your Mac.
- Both `containerPort` and `hostPort` are required; an entry missing either field is skipped.
- Because `extraPortMappings` is set at cluster-creation time but a NodePort is normally
  auto-assigned, **pin a static `nodePort` in your Service** so you know the value in advance.

**Cluster config (`cluster.yaml`):**

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # must match the Service's pinned nodePort
        hostPort: 8080         # port on your Mac; listenAddress defaults to 127.0.0.1
```

**Service with a pinned `nodePort`:**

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
      nodePort: 30080   # pin this so you can set containerPort: 30080 in cluster.yaml
```

```bash
kanata create cluster dev --config cluster.yaml
# After the cluster is ready, http://localhost:8080 reaches my-app.
```

NodePort, LoadBalancer, and Ingress sections below reference this pattern.

---

## ClusterIP

ClusterIP Services work transparently. Any Pod can reach a Service by its ClusterIP or by DNS
name — no extra configuration is required.

```bash
# Both of these work from inside a Pod
curl http://10.96.0.100:8080
curl http://my-service.default.svc.cluster.local:8080
```

Only Ready endpoints receive traffic. Load is distributed across all healthy Pods backing the Service.

---

## NodePort

NodePort Services are supported. To reach a NodePort from your Mac:

- **Ad-hoc**: use `kubectl port-forward` (Option 1 above — fastest, no setup needed).
- **Stable host port**: declare `extraPortMappings` with a pinned `nodePort` in your cluster
  config (see [Option 2](#option-2--extraportmappings-stable-host-port) above).

---

## LoadBalancer

`type: LoadBalancer` Services are supported. kanata automatically assigns a VIP from the
`.200`–`.250` pool of the cluster's subnet and writes it to
`status.loadBalancer.ingress[].ip`.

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

The VIP is reachable from **other Pods inside the cluster** and is useful for in-cluster routing.
It is **not reliably reachable directly from the macOS host Terminal**.

To reach a LoadBalancer Service from your Mac, use either option from
[Reaching services from your Mac](#reaching-services-from-your-mac):

- **Ad-hoc**: `kubectl --context kanata-dev port-forward svc/my-app 8080:80`
- **Stable**: pin a `nodePort` on the Service and declare a matching `extraPortMappings` entry
  under `nodes[]` at cluster-create time (see [Option 2](#option-2--extraportmappings-stable-host-port)).

The pool holds up to 51 VIPs per cluster.

---

## Ingress

Standard `networking.k8s.io/v1` Ingress resources work, but **kanata does not bundle an Ingress
controller**. You deploy your own.

A tested approach:

1. Deploy an Ingress controller (e.g. Traefik) as a `type: LoadBalancer` Service — it receives a
   VIP automatically.
2. Expose the controller to the host via `extraPortMappings` (ports 80 and 443).
   Pin static `nodePort` values on the controller's Service spec so you can set matching
   `containerPort` values in the cluster config.
   See [Option 2](#option-2--extraportmappings-stable-host-port) for the full `extraPortMappings` pattern.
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

After this, `http://localhost` on the Mac reaches the Ingress controller, which routes by
host/path rules.

> **Note**: DNS name resolution for `*.example.com` → `127.0.0.1` is outside kanata's scope.
> Use `/etc/hosts` entries or a local DNS tool such as `dnsmasq` on the Mac for that.

---

## Cluster DNS

CoreDNS runs as a control-plane static pod. Pods resolve cluster names via the `kube-dns`
ClusterIP at `10.96.0.10`.

### What resolves

- `<service>.<namespace>.svc.cluster.local` — full form
- `<service>.<namespace>` — short form (via `ndots:5` search domain expansion)
- `<service>` — if the calling Pod is in the same namespace
- External hostnames (e.g. `api.example.com`) — forwarded to the Mac's DNS resolvers; see
  [External hostname resolution](#external-hostname-resolution) below for details and known
  limitations.

### External hostname resolution

Pods can resolve external hostnames through CoreDNS. At cluster startup kanata reads the Mac's
active DNS resolvers (via SCDynamicStore) and configures CoreDNS to forward non-cluster queries
to them, with `1.1.1.1` and `8.8.8.8` as sequential fallbacks.

```bash
# Works from inside a Pod
curl https://api.example.com
```

**Known limitation**: in split-horizon VPN environments where the host resolver returns
`REFUSED` for public names, CoreDNS does not fall back to the public resolvers and external
hostname resolution will fail. Workarounds: disconnect the VPN, or pass the target address as
an IP literal, environment variable, or ConfigMap entry instead of a hostname.

**Dynamic DNS changes are not detected.** If the Mac's resolvers change after the cluster is
started (e.g. you connect or disconnect a VPN), CoreDNS continues using the resolvers captured
at startup. Recreate the cluster to pick up new resolver settings.

**Reverse DNS (PTR)** lookups for external addresses return `NXDOMAIN`.

What is **not** affected by the limitations above:

- **Image pulls** — kanata fetches container images using the Mac's own network, not from
  inside the Pod VM. Public registries (Docker Hub, ghcr.io, etc.) are reachable without any
  extra configuration.
- **External IP connectivity** — Pods can reach external IP addresses directly over NAT
  regardless of DNS resolver state.

---

## Limitations

| Area | Behavior |
|---|---|
| Pod IP reachability | Pod IPs are local to the Mac and not reachable from other physical hosts. Reach workloads via `kubectl port-forward` or a NodePort/LoadBalancer Service with `extraPortMappings`. |
| External egress | Pods can reach external hosts by hostname (CoreDNS forwards to the Mac's DNS resolvers, with `1.1.1.1`/`8.8.8.8` fallback) and by IP (NAT). Split-horizon VPN DNS that returns `REFUSED` for public names may block external resolution. Image pulls are unaffected. |
| NetworkPolicy | NetworkPolicy objects are accepted but **not enforced** — no traffic is filtered regardless of policy rules. **Do not rely on NetworkPolicy for security testing.** |
| headless Service (`clusterIP: None`) | Not supported. |
| ExternalName Service | Not supported. |
| sessionAffinity | Not supported. |
| Topology Aware Routing | Not supported. All endpoints receive traffic equally. |

---

## Appendix: How kubectl connects and IP reference

### How kubectl connects

`kubectl --context kanata-dev` connects to a local address automatically written into
`~/.kube/config` when the cluster is created. No external network or internet connection is
required.

### IP address reference

| Purpose | Address | Notes |
|---|---|---|
| Cluster subnet | auto-allocated `/24` | Unique per cluster; does not conflict across multiple clusters |
| kubectl endpoint | local address on the Mac | Written to `~/.kube/config` at `kanata create cluster` time |
| kube-dns ClusterIP | `10.96.0.10` | Cluster DNS; forwards to CoreDNS |
| Service CIDR | `10.96.0.0/12` | Kubernetes default |
| LoadBalancer VIP pool | `.200`–`.250` of the cluster subnet | Auto-assigned to `type: LoadBalancer` Services; up to 51 VIPs per cluster |

> **Implementation detail**: for per-component IP assignments and developer-level networking internals, see the [developer guide](../dev/architecture.md).
