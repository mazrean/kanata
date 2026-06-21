# ADR-0010 — attach: stdout/stderr via CRI Log Tail; stdin Not Supported

- Status: Accepted
- Date: 2026-06-13
- Deciders: team-lead, vm-track

## Context

When implementing `kubectl attach` (HTTP upgrade → WebSocket v5.channel.k8s.io) in M5, vm-track confirmed that **`vminitd` has no API to reconnect PID1's stdin after startup**.

There is no gRPC endpoint in vminitd to swap or late-attach to the stdin pipe established when the Pod started, and adding one would require significant changes to the guest-side vminitd.

## Decision

Implement the `/attach/{ns}/{pod}/{container}` WebSocket handler as follows:

- **stdout (ch1) / stderr (ch2)**: use the CRI log tail facility built in M4 (`LogReader.streamWithStream(query:)`) to follow the log file continuously, forwarding `.stdout` entries to ch1 and `.stderr` entries to ch2 based on `CRILogEntry.stream`.
- **stdin (ch0)**: **not supported**. Received ch0 frames are silently discarded. `kubectl attach -i` will establish a connection, but input will not reach the Pod process.
- Status frame (ch3): not returned under normal conditions. Log tail runs with follow=true and continues until the client disconnects or the Pod is deleted.

## Consequences

- `kubectl attach` allows real-time viewing of container stdout/stderr.
- `kubectl attach -i` (stdin) connects successfully but input is silently ignored. Users expecting interactive interaction should use `kubectl exec -it` instead.
- When vminitd gains a stdin reconnect API in the future (M6 or later), the stdin drain portion of `AttachBridge.swift` can be replaced with gRPC forwarding.
- TTY resize (ch4) does not work with attach (log tail has no resize concept).
