# 07 — M23 Spike: vmnet Reservation Limit Census and Validation of Option A (VM Consolidation)

- Target: vmnet.framework (macOS 26.0 API) / Virtualization `NATNetworkInterface(reference:)`
- Implementation: `Sources/spikes/spike-m23-vmnet-census/` (subcommands: `cap` / `one-ref-many` / `serialization-cost`)
- Run date: 2026-06-20
- Run environment: macOS 26 real hardware
- Status: **Completed (all 3 measurements done — empirically supports the ADR-0022 consolidated approach)**

## Validation Goals

ADR-0022 (vmnet reservation model redesign) proposes the "consolidated approach = pod-host directly owns
`vmnet_network_create` and all Pod VMs in the cluster attach to a single network."

This spike verifies three questions with real numbers from a real machine:

1. Does the consolidated approach satisfy the acceptance criterion for multi-cluster (2 simultaneous clusters)
   against the host-wide limit on vmnet reservations?
2. Is Option A — "sharing the same ref across multiple VMs" — technically feasible (does it maintain L2 sharing)?
3. Is the prior understanding that "`create_with_serialization` consumes a reservation" (originating from ADR-0008) correct?

Three measurements were taken:

| Measurement | Subcommand | Content |
|---|---|---|
| **M1** | `cap` | Repeatedly calls `vmnet_network_create` until it fails, counting how many succeed before `VMNET_FAILURE` (1001) (host-wide reservation limit) |
| **M2** | `one-ref-many` | Shares the **same ref** from a single `vmnet_network_create` across multiple `NATNetworkInterface(reference:)` instances to boot multiple VMs. Verifies all VMs start, ping succeeds, and the remaining reservation count is unchanged before and after startup (the key test for Option A) |
| **M3** | `serialization-cost` | Deserializes the same blob multiple times via `create_with_serialization` within the same process and checks whether the remaining reservation count decreases (tests whether serialization consumes a reservation) |

## How to Run

```bash
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
swift build --scratch-path /tmp/m23-census
codesign --force --sign - --entitlements signing/vm.entitlements \
  /tmp/m23-census/debug/spike-m23-vmnet-census

# M1: Count reservation limit
/tmp/m23-census/debug/spike-m23-vmnet-census cap

# M2: Share 1 ref across 3 VMs (Option A key test)
/tmp/m23-census/debug/spike-m23-vmnet-census one-ref-many --vm-count 3

# M3: Reservation cost of in-process deserialization
/tmp/m23-census/debug/spike-m23-vmnet-census serialization-cost --deser-count 3
```

> **Note**: If `--probe-budget` (reservation budget for reading remaining headroom) is too small in `serialization-cost`,
> the probes themselves may saturate near the limit and falsely appear to "consume reservations."
> Probes must be released immediately after each read and run with sufficient margin (under half the limit)
> so they do not affect the remaining reservation count.

## Results

### Overall Verdict

**All 3 measurements completed. Empirically supports Option A (consolidated approach).**

- Host-wide simultaneous `vmnet_network_create` limit = **32**.
- **3 VMs started sharing the same ref, all ping PASS, L2 sharing maintained**, and **3 VMs still consume only 1 reservation**.
- `create_with_serialization` within the same process **consumes 0 reservations**.

### M1: `cap` — Simultaneous `vmnet_network_create` limit = 32

```
=== M1: vmnet_network_create cap ===
create #1   ... VMNET_SUCCESS (remaining headroom probe ok)
create #2   ... VMNET_SUCCESS
...
create #32  ... VMNET_SUCCESS
create #33  ... VMNET_FAILURE (rawValue: 1001)
=== M1 result: simultaneous vmnet_network_create limit = 32 (failure on #33) ===
```

**Interpretation**: The host-wide limit for simultaneous `vmnet_network_create` is **32**. The 33rd call returns `VMNET_FAILURE` (1001).
This 32 becomes "the theoretical host-wide limit on simultaneous clusters in the consolidated approach"
(when 1 cluster = 1 network = 1 reservation).

### M2: `one-ref-many` — 1 ref shared across 3 VMs (PASS, Option A key test)

```
=== M2: one-ref-many (vm-count=3) ===
Headroom probe before startup: headroom = R0
vmnet_network_create succeeded (once only): ref obtained
  Network: 192.168.150.0/24 (with disable_dhcp)
VM-1 started (NATNetworkInterface(reference: ref), IP 192.168.150.2) ... OK
VM-2 started (NATNetworkInterface(reference: ref), IP 192.168.150.3) ... OK
VM-3 started (NATNetworkInterface(reference: ref), IP 192.168.150.4) ... OK
  ↑ all 3 VMs share the same ref
ping VM-1 → gateway (192.168.150.1): PASS
ping VM-2 → gateway (192.168.150.1): PASS
ping VM-3 → gateway (192.168.150.1): PASS
ping VM-1 → VM-2 (192.168.150.3): PASS   (L2 sharing maintained)
ping VM-2 → VM-3 (192.168.150.4): PASS   (L2 sharing maintained)
Headroom probe after startup: headroom = R0   (unchanged from before)
=== M2 verdict: PASS — 1 ref for 3 VMs, L2 sharing maintained, reservation consumed = 1 ===
```

**Interpretation**:
- The **same ref** obtained from a single `vmnet_network_create` can be passed to 3 `NATNetworkInterface(reference:)` instances to boot 3 VMs (all started successfully).
- Each VM → gateway ping PASS, VM ↔ VM ping PASS → **the same L2 is shared**.
- Remaining reservation (headroom) is unchanged before and after startup → **3 VMs still consume only 1 reservation**.
- This is the core of Option A (consolidating VMs into the network-owning process). Regardless of pod count, reservations remain at 1 per network.

### M3: `serialization-cost` — In-process deserialization reservation cost = 0

```
=== M3: serialization-cost (deser-count=3) ===
vmnet_network_create succeeded: ref + copy_serialization blob obtained
Remaining reservations before deserialization: headroom = 31   (1 create consumed from limit of 32)
create_with_serialization #1 (same blob) ... VMNET_SUCCESS, headroom = 31 (unchanged)
create_with_serialization #2 (same blob) ... VMNET_SUCCESS, headroom = 31 (unchanged)
create_with_serialization #3 (same blob) ... VMNET_SUCCESS, headroom = 31 (unchanged)
=== M3 verdict: in-process create_with_serialization reservation cost = 0 ===
```

**Interpretation**:
- Deserializing the same blob 3 times within the same process leaves the remaining reservation at **31, unchanged**.
- **`create_with_serialization` does not consume reservations within the same process (cost = 0)**.
- In other words, reservations are tied to **process × distinct network** — not to the number of deserializations.
  A process owning/restoring a network holds 1 reservation; deserializing it any number of times within
  the same process does not increase the count.

## Implications for Option A

From the 3 measurements, the root cause understanding from ADR-0022 can be refined as follows:

1. **Reservations are tied to process × distinct network** (M3). In-process deserialization is free.
2. Therefore, the reason reservations accumulate in the current model is not "calling `create_with_serialization`"
   but **"1 pod = 1 separate process (shim)"**. Each shim process holds the network as a separate process,
   so reservations stack up (= cross-process is the root cause).
3. The benefit of Option A is not "avoiding deserialization" but **"consolidating VMs into 1 process"** (M2 proves feasibility).
   Discarding `create_with_serialization` / netd / NetdXPC in the consolidated approach yields **simplification** gains
   rather than reservation savings.

**Mapping to acceptance criteria**:
With the consolidated approach, 1 cluster = 1 reservation. Against the limit of 32 (M1),
the acceptance criterion of 2 simultaneous clusters is easily met
(theoretically up to 32 clusters, regardless of pod count).

### Unmeasured Items / Limits of Evidence

- **The per-cross-process reservation cost was not directly measured in this spike.** M3 only shows that
  in-process deserialization costs 0. The evidence that "a separate process holding a network incurs 1 reservation"
  comes from the existing `spike-two-shim` (2 separate shim processes) and the `VMNET_FAILURE` 1001 exhaustion
  observed in production (reservations accumulated with 1 pod = 1 shim). **Remains as a required verification.**
  A measurement directly counting that N separate processes increase reservations by N can be added before
  the main implementation if needed.

## Conclusion

| Measurement | Result | Implication for Option A |
|---|---|---|
| M1 `cap` | Simultaneous `vmnet_network_create` limit = **32** | Consolidated approach supports up to 32 clusters. 2 simultaneous clusters is easily achievable |
| M2 `one-ref-many` | 1 ref × 3 VMs all started + ping PASS + reservation = **1** | Option A (VM consolidation) is technically feasible. Reservation stays at 1 regardless of pod count |
| M3 `serialization-cost` | In-process deserialization reservation cost = **0** | Reservations are tied to "process × distinct network." Root cause is cross-process |

**Adopted architecture** → see `docs/adr/0022-vmnet-pod-host-consolidation.md`.

## References

- `Sources/spikes/spike-m23-vmnet-census/` (this spike binary)
- `docs/adr/0022-vmnet-pod-host-consolidation.md`
- `docs/adr/0008-network-ownership.md` (old model: netd-owned + shim-distributed)
- `docs/spikes/05-cross-process-vmnet.md` (S5: validation of cross-process serialization feasibility)
