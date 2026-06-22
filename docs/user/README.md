# User Guide

kanata runs a real Kubernetes cluster on macOS (Apple Silicon) — no always-on VM or Docker Desktop
required. You pay for what you run: nothing is kept alive until you create a cluster.

> **Context convention:** examples across these guides use `kubectl --context kanata-<name>` (e.g.
> `kanata-dev`). Run `kubectl config use-context kanata-dev` once per shell to omit the flag.

## Reading order

Work through the guides in this order the first time, or jump directly to the one you need:

1. **[Getting Started](./getting-started.md)** — install kanata, create your first cluster, and run a sample Pod in minutes. *Start here.*
2. **[Networking](./networking.md)** — ClusterIP, NodePort, LoadBalancer, Ingress, DNS, and how to reach services from your Mac. *Reach for this when exposing services, hitting DNS questions, or choosing between port-forward and NodePort.*
3. **[Operations](./operations.md)** — view logs, control the cluster service via launchd, and manage image cache. *Reach for this when you need logs, cluster lifecycle control, image cache management, or persistence after reboot.*
4. **[Configuration](./configuration.md)** — ports, subnets, multi-node clusters, and advanced options. *Reach for this when setting up multi-node clusters, custom subnets, or non-default ports. Most users can skip this at first.*
5. **[Troubleshooting](./troubleshooting.md)** — fixes for common problems when things go wrong. *Reach for this when the cluster won't start, Pods fail, or DNS isn't working.*
6. **[Installation](./installation.md)** — full requirements, Homebrew setup details, and uninstall steps. *Reach for this for requirements, install/uninstall reference.*
