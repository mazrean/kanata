# Networking

This document describes the networking features available in a kanata cluster and how to use them.

---

## How kubectl connects

kanata runs kube-apiserver on a fixed IP within the cluster's vmnet subnet.

| Item | Example value (subnet `192.168.100.0/24`) |
|---|---|
| kube-apiserver IP | `192.168.100.2` |
| kube-apiserver port | `6443` |
| apiserver URL | `https://192.168.100.2:6443` |

This address is written into `~/.kanata/clusters/dev/admin.kubeconfig` when the cluster is created,
and is also merged into `~/.kube/config` as the `kanata-dev` context automatically.

`kubectl --context kanata-dev` connects directly to a local address on the macOS host.
No external network is involved — no internet connection is required.

---

## Overview

```
macOS host (Apple Silicon)
┌─────────────────────────────────────────────────────────┐
│                                                         │
│  vmnet (192.168.x.0/24)                                 │
│  ┌──────────────────────────────────────────────────┐   │
│  │                                                  │   │
│  │  .1  host vmnet bridge                           │   │
│  │  .2  kube-apiserver                              │   │
│  │  .3  etcd                                        │   │
│  │  .4  CoreDNS                                     │   │
│  │  .5  gateway VM (node 1; workers: .6, .7, ...)   │   │
│  │  .6-.199  general Pods                           │   │
│  │  .200-.250  LoadBalancer VIP pool                │   │
│  │                                                  │   │
│  └──────────────────────────────────────────────────┘   │
│                                                         │
│  Service CIDR: 10.96.0.0/12   kube-dns: 10.96.0.10     │
└─────────────────────────────────────────────────────────┘
```

> **Note on multi-node IP allocation**: per-node gateway VMs and Pod IPs are both allocated
> from the `.6`–`.199` pool, but kanata assigns them without collision. In a multi-node cluster
> the low addresses in that range are consumed by worker gateways, leaving the remainder for Pods.

---

## Reaching services from your Mac

There are two ways to access a Service running in the cluster from your macOS host.

### Option 1 — `kubectl port-forward` (easiest, no setup required)

For quick, ad-hoc access to any running Service or Pod, use `kubectl port-forward`:

```bash
kubectl --context kanata-dev port-forward svc/<name> 8080:80
# then open http://localhost:8080
```

This works on any cluster, at any time, with no prior configuration. It is the fastest way to
test a Service during development.

### Option 2 — `extraPortMappings` (stable, browser-friendly)

For a host port that is always available (not just while `port-forward` is running), declare the
mapping in your cluster config **before** creating the cluster. This is useful for services you
want to access from a browser or a tool that cannot run `kubectl`.

`extraPortMappings` is read **only at `kanata create cluster` time**. To add or change a mapping
on an existing cluster you must delete and recreate it.

The canonical form is **per-node**: `extraPortMappings` lives under each `nodes[]` entry.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # must equal the Service's nodePort
        hostPort: 8080         # the port on your Mac; listenAddress defaults to 127.0.0.1
```

Both `containerPort` and `hostPort` are required. An entry missing either field is skipped.

Because `extraPortMappings` is set at cluster-creation time but a NodePort is normally
auto-assigned later, **pin a static `nodePort` in your Service spec** so you know the value
in advance:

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

---

## ClusterIP

ClusterIP Services work transparently. Any Pod can reach a Service by its ClusterIP or by DNS name —
no extra configuration is required.

```sh
# ClusterIP example — both of these work from inside a Pod
curl http://10.96.0.100:8080
curl http://my-service.default.svc.cluster.local:8080
```

Only Ready endpoints receive traffic. Load is distributed across all healthy Pods backing the Service.

---

## NodePort

NodePort Services are supported. To reach a NodePort from your Mac, choose one of the two
approaches above. The quickest is `kubectl port-forward`; for a stable host port, use
`extraPortMappings` with a pinned static `nodePort`.

### Example: stable host port via extraPortMappings

Create a cluster config with the NodePort pinned:

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # must equal the Service's nodePort
        hostPort: 8080         # the port on your Mac; listenAddress defaults to 127.0.0.1
```

```sh
kanata create cluster dev --config cluster.yaml
```

Then create your Service with a matching static `nodePort: 30080`. After that, `localhost:8080`
on the Mac forwards to the Service.

---

## LoadBalancer

`type: LoadBalancer` Services are supported. kanata automatically assigns a VIP from the `.200`–`.250`
pool of the cluster subnet and writes it to `status.loadBalancer.ingress[].ip`.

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

```sh
kubectl --context kanata-dev get svc my-app
# NAME     TYPE           CLUSTER-IP    EXTERNAL-IP       PORT(S)        AGE
# my-app   LoadBalancer   10.96.4.21    192.168.100.201   80:31234/TCP   10s
```

The VIP (e.g. `192.168.100.201`) is reachable from **other Pods inside the cluster** and is useful
for in-cluster routing. It is **not reliably reachable directly from the macOS host Terminal**.

To reach a LoadBalancer Service from your Mac, use one of the same two approaches as NodePort:

- **Ad-hoc**: `kubectl --context kanata-dev port-forward svc/my-app 8080:80`
- **Stable**: pin `nodePort` in the Service spec and declare a matching `extraPortMappings` entry
  under `nodes[]` in your cluster config before creating the cluster:

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 31234   # the pinned nodePort of your Service
        hostPort: 8080         # the port on your Mac
```

The pool holds up to 51 VIPs per cluster (`.200`–`.250`).

---

## Ingress

Standard `networking.k8s.io/v1` Ingress resources work, but **kanata does not bundle an Ingress controller**.
You deploy your own.

A tested approach:

1. Deploy an Ingress controller (e.g. Traefik) as a `type: LoadBalancer` Service — it will receive a VIP automatically.
2. Expose that Service to the host via `extraPortMappings` in the cluster config (ports 80 and 443).
   Pin static NodePorts for ports 80 and 443 in the controller's Service spec so you can set
   `containerPort` correctly in the cluster config.
3. Create standard Ingress objects; the controller routes requests to the correct backend Services.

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

> **Note**: DNS name resolution for `*.example.com` → `127.0.0.1` is outside kanata's scope.
> Use `/etc/hosts` entries or a local DNS tool such as `dnsmasq` on the Mac for that.

---

## Cluster DNS

CoreDNS runs as a control-plane static pod with a fixed IP at `podSubnet.4`.
Pods resolve cluster names via `kube-dns` ClusterIP `10.96.0.10`, which forwards queries to CoreDNS.

### What resolves

- `<service>.<namespace>.svc.cluster.local` — full form
- `<service>.<namespace>` — short form (via `ndots:5` search domain expansion)
- `<service>` — if the calling Pod is in the same namespace

### What does NOT resolve

External hostnames (e.g., `google.com`) **cannot** be resolved from inside a Pod.
CoreDNS is dedicated to cluster-internal DNS and does not forward queries to external resolvers.

---

## Container image pulls and external connectivity

**Image pulls work fine.** kanata fetches container images using the Mac's own network, not from
inside the Pod VM. Public registries (Docker Hub, ghcr.io, etc.) are reachable without any extra
configuration — the Mac's internet connection is used directly.

The "no external DNS" limitation described above only affects a **Pod's own runtime traffic**.
A Pod running in the cluster cannot resolve external hostnames (e.g. `api.example.com`), though
it can reach external IPs directly over the gateway NAT if you know the IP address. If your
workload depends on resolving external domain names at runtime, plan accordingly.

---

## Limitations

| Area | Behavior |
|---|---|
| Pod IP reachability | Pod IPs are local to the Mac. They are **not** reachable from other physical hosts. Use a Service to expose Pods externally. |
| External egress | Pods can reach the internet via NAT, but external DNS resolution is unavailable (see above). External connectivity is limited and not guaranteed. |
| NetworkPolicy | NetworkPolicy objects can be created but are **not enforced**. All traffic is allowed regardless of policy rules. |
| Persistence | etcd state survives service restarts (backed by host-path). PVC-backed volumes are also persistent across restarts. Deleting the cluster removes all data permanently. |
| headless Service | Not supported. |
| ExternalName Service | Not supported. |
| sessionAffinity | Not supported. |
| Topology Aware Routing | Not supported. All endpoints receive traffic equally. |

---

## IP address reference

| Purpose | Address | Notes |
|---|---|---|
| Host vmnet bridge | `podSubnet.1` | macOS side of the vmnet bridge |
| kube-apiserver | `podSubnet.2` | Control plane static pod |
| etcd | `podSubnet.3` | Control plane static pod |
| CoreDNS | `podSubnet.4` | Control plane static pod |
| Gateway VM (node 1) | `podSubnet.5` | Workers use `.6`, `.7`, … |
| General Pods | `podSubnet.6`–`.199` | Dynamically allocated; worker gateways also draw from this range in multi-node clusters |
| LoadBalancer VIP pool | `podSubnet.200`–`.250` | Auto-assigned to `type: LoadBalancer` Services |
| kube-dns ClusterIP | `10.96.0.10` | Forwarded to CoreDNS |
| Service CIDR | `10.96.0.0/12` | Kubernetes default |

Subnet example: for a cluster assigned `192.168.100.0/24`, the host bridge is `192.168.100.1`,
kube-apiserver is `192.168.100.2`, and so on.

---

For developer-level details on the networking implementation, see the [developer guide](../dev/architecture.md).
