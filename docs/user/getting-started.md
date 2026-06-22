# Getting Started

The fastest path to launching a Kubernetes cluster on macOS (Apple Silicon) and making it accessible via `kubectl`.

## Prerequisites

- macOS 26 (Tahoe) or later, Apple Silicon (arm64)
- `kubectl` (install via `brew install kubectl` if you don't have it)

See [Installation](./installation.md) for full requirements and what gets installed.

## 1. Install

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

`brew install` starts no background service. A cluster is created in the next step.

## 2. Create a cluster

```bash
kanata create cluster dev
```

This one command handles everything: it generates the PKI and admin kubeconfig, appends a
`kanata-dev` context to `~/.kube/config` without touching your existing contexts or
`current-context`, then starts the cluster and waits until the control plane is ready.
When the command exits successfully, the cluster is up. The first run typically takes 1–2 minutes.

Pass `--no-wait` if you prefer to return immediately and poll status yourself.

> **First-launch permission prompt:** macOS may display a permission request on first launch
> (the vmnet networking framework). Approve it when prompted. If you dismissed the prompt
> without approving, re-enable kanata under **System Settings › Privacy & Security**.

*Optional — watch startup progress:*

```bash
tail -f /tmp/kanata-dev.log
```

## 3. Connect with kubectl

```bash
kubectl --context kanata-dev get nodes
```

The node should already show `Ready` because `kanata create cluster` waited for it.

> **Context tip:** run `kubectl config use-context kanata-dev` once to make this cluster your
> default context, so you can omit `--context kanata-dev` from every command. The examples below
> keep the explicit flag so they work regardless of your current-context.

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
      image: nginx:alpine
      ports:
        - containerPort: 80
```

Apply it and watch (`-w` watches for status changes) until it is `Running`:

```bash
kubectl --context kanata-dev apply -f hello-kanata.yaml
kubectl --context kanata-dev get pod hello-kanata -w
```

Check the logs:

```bash
kubectl --context kanata-dev logs hello-kanata
# /docker-entrypoint.sh: Configuration complete; ready for start up
# ...
```

If the Pod stays `Pending` or becomes `Failed`, see [Troubleshooting](./troubleshooting.md).

**Reach it from your Mac:** `kubectl port-forward` is the quickest way to open a Pod port in your
browser without any extra cluster config:

```bash
kubectl --context kanata-dev port-forward pod/hello-kanata 8080:80
```

> **Note:** `port-forward` runs in the foreground and keeps the connection open until you press
> Ctrl-C. Run it in a separate terminal tab, or append `&` to background it.

Then visit `http://localhost:8080` — you should see the nginx welcome page.

For host-accessible NodePort, LoadBalancer, and Ingress setups, see the
[Networking guide](./networking.md).

## Coming from kind?

You can paste an existing kind cluster config directly into `kanata create cluster dev --config cluster.yaml`. A few differences to keep in mind:

> - **`volumes[].hostPath` in a Pod spec is not supported** — use a PVC with the built-in `standard` StorageClass instead.
> - **`extraPortMappings` is read only at `kanata create cluster` time** — declare host port mappings before creating the cluster (see [Networking](./networking.md)).
> - **Pods resolve external hostnames via CoreDNS**, which forwards to the Mac's DNS resolvers (`1.1.1.1`/`8.8.8.8` fallback). Known limit: a split-horizon VPN whose DNS returns `REFUSED` for public names can block external resolution (see [Networking](./networking.md)).

## Next steps

- [Networking](./networking.md) — ClusterIP, NodePort, LoadBalancer, Ingress, DNS, and constraints
- [Operations](./operations.md) — logs, cluster service control (launchd), image cache, persistence
- [Configuration](./configuration.md) — ports, subnets, multi-node clusters, and advanced options
- [Troubleshooting](./troubleshooting.md) — what to do when things go wrong
- [Installation](./installation.md) — full requirements, cluster management commands, uninstall
