# Developer Documentation

Internal design, implementation, and development workflow documentation for kanata.
For user-facing installation and configuration, see [`../user/`](../user/).

---

## Table of Contents

| Document | Description |
|---|---|
| [architecture.md](architecture.md) | System overview: component diagram, kubelet API data flow, in-process shim design, static pod and self-hosted CP overview |
| [modules.md](modules.md) | Responsibility map for all modules under `Sources/`. Lists key types and dependencies |
| [build-and-test.md](build-and-test.md) | Build, test, and e2e execution instructions |
| [contributing.md](contributing.md) | Contribution guidelines, coding conventions, and PR workflow |

---

## Design Records

- [`../adr/`](../adr/) — Architecture Decision Records (ADRs). All accepted design decisions are consolidated here
- [`../spikes/`](../spikes/) — Spike (proof-of-concept) records. Contains empirical data that informed ADR decisions

---

## Suggested Reading Order

To understand the design, start with `architecture.md`, then explore individual modules in `modules.md`. When you want to run the project, follow `build-and-test.md`.
Each document links to the relevant ADR for significant design decisions.
