# kanata Troubleshooting

Common failure patterns and how to address them.

---

## Cluster won't start / service exits immediately

**Symptom**: The kanata service exits immediately after `kanata create cluster`, or stops shortly after starting.

**What to check first**:

```bash
tail -50 /tmp/kanata-dev.log
```

**Common causes**:

- **vmnet permission not granted**: On first launch macOS may show a permission prompt for network access. If you dismissed it, open System Settings → Privacy & Security and grant the permission to kanata. No `sudo` is required.
- **Port conflict**: Another process is using the kubelet port. Check the log for `bind: address already in use`. Use `--kubelet-port` on `kanata create cluster` to pick a different port, or stop the conflicting process.

After granting the vmnet permission, restart the service — see [Operations Guide → Managing the background service](operations.md#managing-the-background-service).

---

## kubectl cannot connect

**Symptom**: `kubectl --context kanata-dev` reports "connection refused" or "unable to connect to the server."

**Check the cluster is running:**

```bash
kanata get clusters
```

If the cluster shows a non-running status, restart it — see [Operations](operations.md#managing-the-background-service).

**Re-merge kubeconfig if it was manually edited:**

```bash
kanata kubeconfig <name> --merge
```

---

## Node stays NotReady or Unknown

### Node stays `NotReady`

The control plane VMs take **1–2 minutes** to start after the service launches. This is normal. Wait and then recheck:

```bash
kubectl --context kanata-dev get nodes
```

If the node is still `NotReady` after a few minutes:

1. Check the log for errors:
   ```bash
   tail -f /tmp/kanata-dev.log
   ```

2. Verify the apiserver is reachable:
   ```bash
   kubectl --context kanata-dev cluster-info
   ```

3. Check whether control plane pods are running:
   ```bash
   kubectl --context kanata-dev get pods -A
   ```

If anything looks corrupted, delete and recreate the cluster:

```bash
kanata delete cluster dev
kanata create cluster dev
```

### Node becomes `Unknown`

The kanata process stopped updating the node Lease. Check for a crash and restart if needed:

```bash
tail -f /tmp/kanata-dev.log
launchctl print gui/$(id -u)/io.kanata.kanata.dev
```

See [Operations Guide → Managing the background service](operations.md#managing-the-background-service) to restart.

---

## Pod not running

**What to check** for any Pod not transitioning to `Running`:

```bash
kubectl --context kanata-dev describe pod <pod-name>
kubectl --context kanata-dev get events --field-selector involvedObject.name=<pod-name>
```

**Pod stuck in Pending**: The scheduler cannot place the Pod. Common causes: `nodeSelector` or taints/tolerations that do not match any node; a large image still pulling (check the log for pull progress). kanata nodes do not carry special taints — standard Pods schedule without extra tolerations.

**Pod in CrashLoopBackOff**: The container starts but exits. Check the previous container's logs:

```bash
kubectl --context kanata-dev logs <pod-name> --previous
```

Common causes: missing entrypoint, configuration error on startup, failing liveness probe. Fix the Pod spec or image, then redeploy.

> **Note**: `kubectl attach -i` is accepted but stdin input is silently ignored. Use `kubectl exec -it` for interactive sessions.

---

## Pod stuck or becomes Failed

### Unsupported fields

The following fields are not supported. Specifying them causes the Pod to enter `Failed` state and records a Warning Event:

- `hostNetwork: true`
- `hostPID: true` / `hostIPC: true`
- `privileged: true`
- `capabilities.add`
- `seccompProfile` (Pod-level and container-level)
- `seLinuxOptions` (Pod-level and container-level)
- `hostPath` volumes in user Pod specs

Check Events to find the offending field:

```bash
kubectl --context kanata-dev get events --field-selector involvedObject.name=<pod-name>
```

Remove or replace the unsupported field and redeploy.

**Note on NetworkPolicy**: NetworkPolicy objects can be created but are not enforced — no traffic is filtered between Pods.

**Note on PersistentVolumeClaims**: kanata includes a built-in `standard` StorageClass. PVCs that reference `standard` or use no StorageClass are provisioned automatically — no CSI driver needed. If a PVC stays `Pending`, check that `storageClassName` is `standard` or empty. Note: `hostPath` volumes in user Pod specs are not supported — use a PVC instead.

---

## Can't reach a Service from the host

Pod IPs are not directly reachable from the macOS host. NodePort and LoadBalancer Services are automatically reachable at `localhost:<nodePort>` — check `kubectl get svc` for the assigned port. For ClusterIP Services or a custom local port, use `kubectl port-forward`. See [Networking](networking.md) for all options.

---

## DNS not resolving

First check that CoreDNS is running — it starts after the apiserver and etcd and may be temporarily unavailable for 1–2 minutes after cluster creation:

```bash
kubectl --context kanata-dev get pods -A | grep coredns
kubectl --context kanata-dev logs -n kube-system <coredns-pod-name>
```

Pods normally recover via retry once CoreDNS is up. External names (e.g. `example.com`) are forwarded to the Mac's DNS resolvers, with `1.1.1.1` and `8.8.8.8` as fallbacks.

If external names fail, the most likely cause is a split-horizon VPN — see [Networking](networking.md#cluster-dns) for details and workarounds.

---

## Related documents

- [Operations](operations.md) — launchd control, logs, image cache
- [Networking](networking.md) — Services, LoadBalancer, extraPortMappings, DNS
- [Configuration Reference](configuration.md) — CLI flags and cluster config YAML
