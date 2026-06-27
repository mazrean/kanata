# User Guide

Real Kubernetes on macOS — no always-on VM, no Docker Desktop, nothing running until you create a cluster.

> **Context convention:** examples use `kubectl --context kanata-<name>` (e.g. `kanata-dev`). Run `kubectl config use-context kanata-dev` once to set it as your default.

## Guides

1. **[Getting Started](getting-started.md)** — install, create your first cluster, and run a Pod. *Start here.*
2. **[Networking](networking.md)** — ClusterIP, NodePort, LoadBalancer, Ingress, and DNS.
3. **[Operations](operations.md)** — logs, cluster service control, image cache, and persistence.
4. **[Configuration](configuration.md)** — multi-node clusters, custom subnets, and advanced options.
5. **[Troubleshooting](troubleshooting.md)** — fixes for when things go wrong.

**[Installation reference](installation.md)** — `create`, `list`, `delete`, and `kubeconfig` command flags, plus uninstall steps. *(Not required reading — jump here when you need the full command reference.)*
