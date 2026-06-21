# Getting Started

The fastest path to launching a Kubernetes cluster on macOS (Apple Silicon) and making it accessible via `kubectl`.

## Prerequisites

- macOS 26 (Tahoe) or later, Apple Silicon (arm64)

See [Installation](./installation.md) for full requirements and what gets installed.

## 1. Install

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

After `brew install` completes, kanata does not auto-start anything. Create a cluster in the next step.

## 2. Create a cluster

```bash
kanata create cluster dev
```

This one command handles everything: it generates the PKI and admin kubeconfig automatically, appends a `kanata-dev` context to `~/.kube/config` without touching your existing contexts or `current-context`, then registers and starts the cluster as a background service via launchd.

By default the command **waits** for the control plane to become ready before returning. When it exits successfully, the cluster is up. If you prefer not to block, pass `--no-wait` and check status manually.

> **First-launch permission prompt:** macOS may display a permission request on first launch
> (the vmnet networking framework). Approve it when prompted. If you dismissed the prompt
> without approving, re-enable kanata under **System Settings › Privacy & Security**.

The control plane (kube-apiserver, etcd, CoreDNS) takes roughly 1–2 minutes to initialize. To watch startup progress:

```bash
tail -f /tmp/kanata-dev.log
```

A successful node will appear as `Ready` in the log output. Alternatively, wait declaratively:

```bash
kubectl --context kanata-dev wait --for=condition=Ready node --all --timeout=180s
```

## 3. Connect with kubectl

```bash
kubectl --context kanata-dev get nodes
```

Wait until the node shows as `Ready` (typically 1–2 minutes). To make this cluster your default context:

```bash
kubectl config use-context kanata-dev
kubectl get nodes
```

## 4. Run a sample Pod

Regular Pods work as-is. Like kind, no special nodeSelector or toleration is needed.

Save the following as `hello-kanata.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: hello-kanata
spec:
  containers:
    - name: hello
      image: alpine:3.20
      command: ["sh", "-c", "echo hello from kanata && sleep 3600"]
```

Apply it and watch until it is `Running`:

```bash
kubectl --context kanata-dev apply -f hello-kanata.yaml
kubectl --context kanata-dev get pod hello-kanata -w
```

Check the logs:

```bash
kubectl --context kanata-dev logs hello-kanata
# hello from kanata
```

If the Pod stays `Pending` or becomes `Failed`, see [Troubleshooting](./troubleshooting.md).

**Optional — reach it from your Mac:** `kubectl port-forward` is the quickest way to open a Pod or Service in your browser without any extra cluster config:

```bash
kubectl --context kanata-dev port-forward pod/hello-kanata 8080:80
```

Then visit `http://localhost:8080`. For host-accessible NodePort, LoadBalancer, and Ingress setups, see the [Networking guide](./networking.md).

## Next steps

- [Installation](./installation.md) — full requirements, cluster management commands, uninstall
- [Configuration](./configuration.md) — ports, subnets, multi-node clusters, and advanced options
- [Networking](./networking.md) — ClusterIP, NodePort, LoadBalancer, Ingress, DNS, and constraints
- [Troubleshooting](./troubleshooting.md) — what to do when a node does not become Ready
