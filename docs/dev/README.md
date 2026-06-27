# Developer Documentation

kanata is a Swift agent that makes a macOS (Apple Silicon) host appear as a Kubernetes worker node.
Its defining property is a strict 1-to-1 mapping: **every Pod runs as an independent lightweight Linux VM** using the Apple Containerization framework.
The host OS never executes container workloads directly; VM-level isolation is always in effect.

---

## Your First Hour

**Get it running first, then understand the design.**

1. **[getting-started.md](getting-started.md)** — Bootstrap your environment, build the binary, spin up your first cluster, and confirm `kubectl get nodes` is green. Start here.
2. **[architecture.md](architecture.md)** — System overview: component diagram, Pod lifecycle, GatewayVM, kubelet API data flow, static pods, and multi-node topology. Read this once you have a running cluster.
3. **[modules.md](modules.md)** — Per-module responsibility map for all `Sources/` targets. Reference this when you need to find where a behaviour lives.
4. **[build-and-test.md](build-and-test.md)** — Build commands, unit tests, kind clusters, and e2e scripts. Return here whenever you need to run something.
5. **[contributing.md](contributing.md)** — ADR process, spike conventions, branch/commit style, and toolchain notes. Read before opening a PR.
6. **[glossary.md](glossary.md)** — Project-specific terms (GatewayVM, PodHost, vmnet, run-node, …). Look things up here as you go.

---

## Document Map

| Document | Description |
|---|---|
| [getting-started.md](getting-started.md) | Step-by-step onboarding: toolchain, build, cluster creation, smoke test |
| [architecture.md](architecture.md) | Component diagram, Pod hosting model, kubelet API data flow, GatewayVM, static pods, multi-node |
| [modules.md](modules.md) | Responsibility, key types, and dependencies for each `Sources/` module |
| [build-and-test.md](build-and-test.md) | Build, unit tests, kind cluster setup, e2e test execution |
| [contributing.md](contributing.md) | ADR/spike process, branch and commit conventions, toolchain notes |
| [glossary.md](glossary.md) | Definitions of kanata-specific vocabulary |

---

## Design Records

- **[../adr/](../adr/)** — Architecture Decision Records. All accepted design decisions live here. Each doc in this directory links to the relevant ADR.
- **[../spikes/](../spikes/)** — Spike (proof-of-concept) reports. Empirical data and GO/NO-GO verdicts that informed ADR decisions.

---

## User Documentation

End-user installation, configuration, and CLI reference: **[../user/](../user/)**
