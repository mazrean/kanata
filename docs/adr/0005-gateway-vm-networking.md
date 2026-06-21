# ADR-0005 — Gateway VM Networking: X2 Adopted (NAT Kernel + masquerade)

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

Making Kubernetes ClusterIP services (`10.96.0.0/16`) reachable from Pod VMs requires NAT to map VIPs to real IPs. A gateway VM approach — running DNAT + masquerade across multiple VMs on a `VmnetNetwork` — was validated in the S2 spike (`docs/spikes/02-gateway.md`).

### vmnet Behavior (confirmed in S2)

- **No src IP check**: frames with unregistered src IPs still reach the destination VM (proved in D1/D2)
- **ARP proxy reply for unknown dst IP**: vmnet bridge replies to ARP for unregistered dst IPs and absorbs the frame on the Mac side — route around this by pointing Pod VM default routes at the gateway

### Problem with the kata Prebuilt Kernel

The kata prebuilt kernel (`vmlinux.container`) has `CONFIG_NF_NAT` disabled, so `nft add table ip nat` fails with `Not supported`. This kernel cannot be used for the gateway VM.

### Adopted Alternative: X2 (vminit Kernel Swap)

The containerization upstream `kernel/config-arm64` includes `CONFIG_NF_NAT=y` / `NFT_NAT=y` / `NFT_MASQ=y`. Building linux-6.18.5 with this config and using it for the gateway VM makes nftables DNAT + masquerade work (confirmed by Test A PASS).

## Decision

### Kernel Selection

- **gateway VM**: `linux-6.18.5-kanata-nat` (based on containerization `kernel/config-arm64`, custom build)
- **Pod VM**: kata prebuilt kernel (no change needed — Pod VMs do not require NAT)

Build: `make fetch-nat-kernel-source && make build-nat-kernel`  
Output: `.artifacts/nat-kernel/vmlinux`

### nft Ruleset (applied and verified in Test A)

```
table ip nat {
    chain prerouting {
        type nat hook prerouting priority filter; policy accept;
        ip daddr 10.96.0.1 tcp dport 80 dnat to <pod-ip>:80
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip daddr <pod-ip> masquerade
    }
}
```

**masquerade is required** — without it, DNAT delivers packets to the Pod but replies follow asymmetric routing and never return (Test B: exit=28 timeout confirms this).

### Required Design Constraint (derived from D2)

**Pod VM default routes must point at the gateway.**

After un-DNAT + reverse masquerade, the final hop has src=ClusterIP (an IP not registered in vmnet), but D2 directly confirmed via tcpdump that frames with src=ClusterVIP reach the client VM. Replies fail because the client has no route to ClusterIP and triggers ARP. With the default route pointing at the gateway, delivery is L2-direct without ARP.

### Rejected Alternatives

- **X1 (Mac userspace NAT)**: not needed since X2 works
- **X4 (L7 proxy)**: X2 is preferred to preserve ClusterIP semantics; consider X4 only if both X2 and X1 fail

## Consequences

- Only the gateway VM requires a custom-built kernel — the build step (`make build-nat-kernel`) must be included in the developer setup
- Setting Pod VM default routes is mandatory — wire this into the Pod VM boot sequence (netconf) in M1
- One gateway VM per VmnetNetwork — whether there is one gateway per node or one per Pod network is decided in M1
- **Fallback**: if X2 causes production issues, consider X4 (L7 proxy)

## Proof Data

Full S2 spike test results: `docs/spikes/02-gateway.md`

| Test | Result |
|---|---|
| Test A: curl 10.96.0.1 (X2 NAT kernel + masquerade) | PASS (nginx 200 OK) |
| Test B: without masquerade | FAIL (as expected, exit=28 timeout) |
| D1: unregistered src IP frame reaches target (outbound) | PASS |
| D2: src=ClusterVIP frame reaches client (outbound) | PASS |
