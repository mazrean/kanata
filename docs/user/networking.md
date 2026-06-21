# Networking

This document describes the networking model of kanata and the behaviors and constraints users should be aware of.

---

## kubectl connection target in self-host mode

In self-host mode (default), kube-apiserver runs on a fixed IP on the vmnet subnet.

| Item | Value (when pod-subnet is `192.168.210.0`) |
|---|---|
| kube-apiserver IP | `192.168.210.2` |
| kube-apiserver port | `6443` |
| apiserver URL | `https://192.168.210.2:6443` |

This URL is written to `~/.kanata/admin.kubeconfig` on the first startup of kanata,
and is also referenced from the context `kanata` in `~/.kube/config`.

`kubectl --context kanata` connects directly to a local address on the macOS host.
No external network is involved, so no internet connection is required.

---

## Overview

```text
                         macOS host (Apple Silicon)
  +------------------------------------------------------------------+
  |                                                                  |
  |  vmnet (virtual L2 bridge)  192.168.x.0/24                      |
  |  +---------------------------------------------------------------+ |
  |  |                                                               | |
  |  |  GatewayVM (.1)          Pod VM (.5+)     CoreDNS VM (.4)   | |
  |  |  +-------------+         +----------+    +--------------+    | |
  |  |  | kube-proxy  |  DNAT   |  Pod A   |    |  CoreDNS     |   | |
  |  |  | (nftables)  |<--------|          |    |  :53         |   | |
  |  |  |             |         +----------+    +--------------+   | |
  |  |  | masquerade  |         +----------+          ^            | |
  |  |  +-------------+         |  Pod B   |          |            | |
  |  |         |                +----------+    kube-dns DNAT      | |
  |  |         |  ClusterIP->PodIP              (10.96.0.10 ->     | |
  |  |         +---------------------------------------------+     | |
  |  |                                                  .4:53)|     | |
  |  +---------------------------------------------------------------+ |
  |                        ^                                          |
  |            (communication with external clusters via kubectl/kubeconfig) |
  +------------------------------------------------------------------+
```

Each Pod VM uses the gateway VM (`.1`) as its default route,
and all intra-cluster communication passes through the vmnet bridge.

---

## Pod IP

Each Pod is assigned an IP within the macOS-local vmnet subnet.

- Pod IPs are allocated sequentially starting from the first available address in the range `.2` to `.254`.
- `.1` is reserved for the gateway VM, and `.2`/`.3`/`.4` are reserved for CP static pods (kube-apiserver/etcd/CoreDNS), so general Pods are effectively allocated `.5` and above.
- The entire subnet exists on the macOS vmnet bridge.

**Limitation**: Pod IPs are not directly reachable from outside the macOS host.
Pods on the same Mac can communicate with each other, but direct routing from Pods on other nodes (e.g., Linux nodes) to kanata Pod IPs does not work.

To access kanata Pods from other nodes in the cluster, use a Service (ClusterIP or NodePort).

---

## Service (ClusterIP)

Kubernetes assigns a virtual IP within `10.96.0.0/16` to ClusterIP Services.
kanata uses nftables on the gateway VM to DNAT traffic to ClusterIP to the actual Pod IP,
and uses masquerade to correctly return reply packets.

### How it works

1. When a packet is sent from a Pod VM to `ClusterIP:port`, it arrives at the gateway VM (.1) via the default route.
2. The nftables DNAT rule on the gateway VM forwards it to the actual Pod IP.
3. The actual Pod (within the same vmnet) returns the response, which masquerade routes back to the Pod VM.

```text
Pod VM -> GatewayVM(DNAT) -> actual Pod VM -> GatewayVM(masquerade) -> Pod VM
```

Load balancing is round-robin (`numgen inc mod N`). Only Ready endpoints are targeted.

### Currently supported Service types

| type | Status |
|---|---|
| ClusterIP | Supported |
| NodePort | Supported (see below) |
| LoadBalancer | Not supported (to be considered in a future ADR) |
| ExternalName | Not supported |
| headless Service | Not supported (planned for the future) |

---

## Cluster DNS

kanata starts CoreDNS as a CP static pod and provides A record resolution in the
`<svc>.<ns>.svc.cluster.local` format.

### CoreDNS placement

CoreDNS runs as an independent lightweight Linux VM with a fixed IP of `podSubnet.4`
(e.g., `192.168.x.4`). Since it runs as a separate process from GatewayVM, DNS failures
do not affect the gateway VM.

### DNS query path

`/etc/resolv.conf` inside Pod VMs is configured with `nameserver 10.96.0.10` (kube-dns ClusterIP).

```text
Pod VM
  +- DNS query -> 10.96.0.10:53
       +- GatewayVM nftables DNAT -> CoreDNS VM (podSubnet.4):53
            +- returns A record from cluster.hosts
```

The GatewayVM statically DNATs `10.96.0.10` to `podSubnet.4:53`,
so Pods can use DNS without changing the kube-dns ClusterIP.

### Resolvable names

- `<service>.<namespace>.svc.cluster.local`
- `<service>.<namespace>` (search domain expansion with ndots:5)

External hostnames (e.g., `google.com`) cannot be resolved. CoreDNS is dedicated to cluster DNS
and does not perform external forwarding (because the gateway VM cannot reach the internet).

### DNS startup timing

During the kanata startup sequence, DNS is temporarily unavailable until the CoreDNS VM becomes Ready.
Pods normally recover automatically via timeout/retry. CP Pods with `dnsPolicy: None` are not affected.

---

## NodePort

When a NodePort Service is created, it becomes accessible on a port of the kanata host (macOS).

- nftables on the GatewayVM forwards NodePort traffic to the actual Pod IP.
- Accessible from the macOS host via `localhost:<nodePort>`.

Detailed implementation will be expanded in a future milestone.

---

## Out of scope / not supported

| Feature | Status |
|---|---|
| NetworkPolicy | Not supported. Pods are set to Failed and an Event is recorded if specified |
| Direct Pod IP access from other nodes | Not supported (Pod IPs exist only within the macOS-local vmnet) |
| hostNetwork | Not supported (Pods are set to Failed and an Event is recorded if specified) |
| sessionAffinity | Not supported (planned for the future via the nft `ct` module) |
| SRV / PTR records | Not supported |
| Topology Aware Routing | Not supported (all endpoints distributed equally) |
| headless Service | Not supported |
| External name resolution (DNS outside the cluster) | Not supported (CoreDNS has no external forwarding) |

---

## Appendix: IP address assignment summary

| Purpose | IP | Notes |
|---|---|---|
| GatewayVM | `podSubnet.1` | nftables / kube-proxy |
| kube-apiserver (CP) | `podSubnet.2` | CP static pod |
| etcd (CP) | `podSubnet.3` | CP static pod |
| CoreDNS (CP) | `podSubnet.4` | CP static pod |
| General Pods (dynamic) | `podSubnet.5` to `.254` | Allocated sequentially from the first available address, excluding `.1` to `.4` |
| kube-dns ClusterIP | `10.96.0.10` | GatewayVM DNATs to CoreDNS |
| ClusterIP range | `10.96.0.0/16` | Kubernetes standard |

---

## Related resources

- Network design details -> `../dev/architecture.md` (dev-D)
- Background on gateway VM selection -> `../adr/0005-gateway-vm-networking.md`
- netns approach and GatewayControl protocol -> `../adr/0011-gateway-vm-netns-and-control-protocol.md`
- CoreDNS static pod migration -> `../adr/0016-coredns-static-pod.md`
