# User Guide

kanata runs a real Kubernetes cluster on macOS (Apple Silicon) — no always-on VM or Docker Desktop
required. You pay for what you run: nothing is kept alive until you create a cluster.

> **Context convention:** examples across these guides use `kubectl --context kanata-<name>` (e.g.
> `kanata-dev`). Run `kubectl config use-context kanata-dev` once per shell to omit the flag.

## Reading order

Work through the guides in this order the first time:

1. **[Getting Started](./getting-started.md)** — install kanata, create your first cluster, and run a sample Pod in minutes.
2. **[Networking](./networking.md)** — ClusterIP, NodePort, LoadBalancer, Ingress, DNS, and how to reach services from your Mac.
3. **[Operations](./operations.md)** — view logs, control the cluster service via launchd, and manage image cache.
4. **[Configuration](./configuration.md)** — ports, subnets, multi-node clusters, and advanced options (most users can skip this at first).
5. **[Troubleshooting](./troubleshooting.md)** — fixes for common problems when things go wrong.
6. **[Installation](./installation.md)** — full requirements, Homebrew setup details, and uninstall steps (reference).

## Quick-reference table

| Guide | When to reach for it |
|---|---|
| [Getting Started](./getting-started.md) | First time using kanata |
| [Networking](./networking.md) | Exposing services, DNS questions, port-forward vs NodePort |
| [Operations](./operations.md) | Logs, cluster lifecycle, image cache, persistence after reboot |
| [Configuration](./configuration.md) | Multi-node clusters, custom subnets or ports |
| [Troubleshooting](./troubleshooting.md) | Cluster won't start, Pod failures, DNS issues |
| [Installation](./installation.md) | Requirements, install/uninstall reference |
