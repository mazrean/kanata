# Getting Started

The fastest path to a running Kubernetes cluster on macOS. Requires macOS 26+ (Tahoe), Apple Silicon, and `kubectl` (`brew install kubectl` if you don't have it).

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

Expected output:

```
Waiting for control plane (timeout: 300s)...
  ✓ apiserver /readyz ok
  ✓ etcd
  ...
Cluster 'dev' created. Try: kubectl --context kanata-dev get nodes
```

First creation typically takes 1-2 minutes. This also adds a `kanata-dev` context to `~/.kube/config` without touching your existing contexts or `current-context`.

Pass `--no-wait` to return immediately and poll status yourself.

> **First-launch permission prompt:** macOS may ask for a permission on first launch (the networking framework). Approve it when prompted. If you dismissed it, re-enable kanata under **System Settings → Privacy & Security**.

*Optional — watch startup progress:*

```bash
tail -f /tmp/kanata-dev.log
```

## 3. Connect with kubectl

```bash
kubectl --context kanata-dev get nodes
```

The node shows `Ready` immediately because `kanata create cluster` waited for the control plane.

> **Tip:** run `kubectl config use-context kanata-dev` once to make this cluster your default context and omit `--context kanata-dev` from every command. The examples below keep the explicit flag so they work regardless of your current context.

## 4. Run a Pod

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

Apply it and watch until it is `Running`:

```bash
kubectl --context kanata-dev apply -f hello-kanata.yaml
kubectl --context kanata-dev get pod hello-kanata -w
```

Check the logs:

```bash
kubectl --context kanata-dev logs hello-kanata
```

If the Pod stays `Pending` or becomes `Failed`, see [Troubleshooting](troubleshooting.md).

**Reach it from your Mac:** `kubectl port-forward` is the quickest way to open a Pod port locally:

```bash
kubectl --context kanata-dev port-forward pod/hello-kanata 8080:80
```

> `port-forward` runs in the foreground. Run it in a separate terminal tab, or append `&` to background it.

Visit `http://localhost:8080` — you should see the nginx welcome page.

**NodePort and LoadBalancer services** are automatically bound on your Mac: a Service with `nodePort: 30080` is reachable at `localhost:30080` with no extra setup. See [Networking](networking.md) for the full picture, including Ingress and stable host ports via `extraPortMappings`.

## Coming from kind?

You can paste an existing kind cluster config directly into `kanata create cluster dev --config cluster.yaml`. A few differences to keep in mind:

- **`volumes[].hostPath` in a Pod spec is not supported** — use a PVC with the built-in `standard` StorageClass instead.
- **`extraPortMappings` is read only at `kanata create cluster` time** — declare host port mappings before creating the cluster (see [Networking](networking.md)).
- **Pods resolve external hostnames via CoreDNS**, which forwards to the Mac's active DNS resolvers, with 1.1.1.1 and 8.8.8.8 as sequential fallbacks. Known limit: split-horizon VPN DNS can block external resolution (see [Networking](networking.md)).

## Stopping the cluster

kanata runs as a macOS background service. To stop:

```bash
launchctl bootout gui/$(id -u) ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

To restart, replace `bootout` with `bootstrap`. See [Operations](operations.md) for details.

## Next steps

- [Networking](networking.md) — ClusterIP, NodePort, LoadBalancer, Ingress, DNS
- [Operations](operations.md) — logs, cluster service control, image cache, persistence
- [Configuration](configuration.md) — multi-node clusters, custom subnets, advanced options
- [Troubleshooting](troubleshooting.md) — what to do when things go wrong
- [Installation](installation.md) — cluster lifecycle commands and uninstall reference
