# ADR-0008 — VmnetNetwork Ownership: Network-Owner Process Creates via C API and Distributes raw xpc_object_t to Shims

- Status: Accepted — **M2-a XPC Gate VERIFIED (2026-06-13)**
- Date: 2026-06-13
- Deciders: mazrean

## Context

ADR-0004 (shim process model) left cross-process VmnetNetwork sharing as an open question ("unverified, deferred to M1"). The S5 spike (`docs/spikes/05-cross-process-vmnet.md`) validated four approaches, with S5-4 succeeding.

### S5 Spike Results

| Approach | Verdict | Rationale |
|---|---|---|
| S5-1: independent VmnetNetwork with same subnet | FAIL | `vmnet_network_create` returns VMNET_FAILURE — subnet reservation conflict |
| S5-2: serialization via containerization | Not possible | `VmnetNetwork.reference` is `private` |
| S5-3: C API direct + serialization blob file transfer | FAIL | Decomposing and reconstructing xpc_object_t byte stream breaks L2 sharing |
| S5-4: faithful recreation of apple/container (disable_dhcp + raw xpc_object_t) | **PASS (inproc)** | **Within the same process**: raw xpc_object_t deserialized twice → VM-to-VM ping 5/5 PASS (rtt ~0.5ms) |

**Scope of S5-4 evidence**: S5-4 was validated within a single process. **Transfer of raw xpc_object_t across an actual XPC connection between kanata-netd and pod-shim is unproven**. The production rationale rests solely on the upstream track record of apple/container shipping the same architecture. Real-XPC behavior is verified in the M2 kanata-netd integration test.

### Conditions Confirmed by S5-4

1. Call `vmnet_network_configuration_disable_dhcp(config)`
2. Pass the return value of `vmnet_network_copy_serialization` (`xpc_object_t`) **directly** to `vmnet_network_create_with_serialization` — do not convert to a byte stream and reconstruct
3. The network-owner process must keep the `vmnet_network_ref` alive (L2 is maintained as long as the process is running)

### Correspondence with apple/container

apple/container (2026) ships this architecture in production:
- `ReservedVmnetNetwork.swift`: creates via vmnet C API + obtains and holds raw xpc_object_t via `vmnet_network_copy_serialization`
- `NetworkHarness.swift`: embeds raw xpc_object_t in XPC reply via `xpc_dictionary_set_value(reply, "additionalData", refObject)`
- `NonisolatedInterfaceStrategy.swift`: restores the ref via `vmnet_network_create_with_serialization(additionalData.underlying, &status)` → attaches to VM via `NATNetworkInterface(reference:)`

## Decision

**Network-owner process (kanata-netd equivalent) + raw xpc_object_t distribution to shims**

```
kanata → kanata-netd (owns VmnetNetwork, always running)
    │       vmnet C API: vmnet_network_create (VMNET_SHARED_MODE, disable_dhcp)
    │       vmnet_network_copy_serialization → holds raw xpc_object_t
    │
    ├── pod-shim-1 requests raw xpc_object_t via XPC
    │       vmnet_network_create_with_serialization(raw_xpc_obj)
    │       → NATNetworkInterface(reference:) boots VM
    │
    └── pod-shim-2 requests raw xpc_object_t via XPC
            vmnet_network_create_with_serialization(raw_xpc_obj)
            → NATNetworkInterface(reference:) boots VM
```

**Important: xpc_object_t handling**
- The return value of `vmnet_network_copy_serialization` is `XPC_TYPE_DICTIONARY`; distribute it as-is without converting to a byte stream
- When passing over an XPC connection, use `xpc_dictionary_set_value(reply, key, rawXpcObj)`
- Decomposing into a byte stream (`xpc_dictionary_get_data`) and reconstructing (`xpc_dictionary_create_empty` + `xpc_dictionary_set_data`) prevents joining the same L2 (the root cause of S5-3's failure)

## Consequences

### Positive

- S5-4 (inproc) confirmed VM-to-VM ping 5/5 PASS. In-process behavior is proven
- apple/container ships the same architecture (XPC-transported raw xpc_object_t) in production — upstream track record
- Shim processes only need to receive the raw xpc_object_t from kanata-netd — simple
- `vmnet_network_create_with_serialization` can be called multiple times on the same xpc_object_t (proven in S5-4)

### Negative (known trade-offs)

- **kanata-netd is a SPOF**: if kanata-netd crashes, all Pod network connectivity is lost. apple/container ships the same design, making this an accepted architectural trade-off
- If kanata-netd restarts and the vmnet_network_ref is released, existing shims must reconnect and obtain a new ref

### M2 Required Verification Gate — **VERIFIED (2026-06-13)**

**Proven with launchd Mach service (io.kanata.netd) + two independent client processes.**

Environment:
- kanata-netd: running as launchd LaunchAgent (MachServices: io.kanata.netd)
- Client A: PID 8762 — NetdClient() → received blob → vmnet_network_create_with_serialization → VM boot
- Client B: PID 8785 — NetdClient() → received blob → vmnet_network_create_with_serialization → VM boot
- VM-to-VM ping: 5/5 PASS, 0% packet loss, rtt avg 0.753ms

Core finding proven: **a vmnet_network_ref deserialized by a separate process can join the same L2.**  
xpc-gate execution date: 2026-06-13

## Implementation Notes

### MachServices Key is Required in the launchd XPC Service plist

When registering kanata-netd as a launchd LaunchAgent, the plist **must include the `MachServices` key**. Without it, launchd does not reserve the service name (`io.kanata.netd`), causing netd's own listener creation to fail with `Connection invalid` and entering a KeepAlive restart loop. Client connections also fail with `Connection invalid`.

```xml
<key>MachServices</key>
<dict>
    <key>io.kanata.netd</key>
    <true/>
</dict>
```

Without this setting, the symptom is "can't create XPC listener → KeepAlive restarts → same failure repeats." The symptom looks like a client-side problem, but the cause is in the plist.

## Proof Data

Full S5 spike test results: `docs/spikes/05-cross-process-vmnet.md`

| Test | Result |
|---|---|
| S5-1: create a second VmnetNetwork with the same subnet | FAIL (VMNET_FAILURE) |
| S5-2: VmnetNetwork.reference accessibility in containerization | private — not possible |
| S5-3: C API serialization blob reconstruction + NATNetworkInterface | FAIL (L2 sharing broken) |
| S5-4: disable_dhcp + direct raw xpc_object_t + NATNetworkInterface | **PASS (ping 5/5, rtt ~0.5ms)** |
| Necessity of vmnet_network_configuration_disable_dhcp | Required (same as apple/container) |
| Can raw xpc_object_t be passed to vmnet_network_create_with_serialization multiple times | Yes (proven in S5-4) |
| **M2-a XPC gate: cross-process-boundary deserialize → 2 VMs → ping** | **PASS (2026-06-13, PID 8762/8785, ping 5/5, rtt avg 0.753ms)** |
