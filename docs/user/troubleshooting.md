# kanata Troubleshooting

Common failure patterns, how to address them, and frequently asked questions.

---

## Cluster won't start / service exits immediately

**Symptom**: The kanata service exits immediately after `kanata create cluster`, or stops shortly after starting.

**What to check first**:

```bash
tail -50 /tmp/kanata-dev.log
```

**Common causes**:

- **vmnet permission not granted**: On first launch macOS may show a permission prompt for network access. If you dismissed it, open System Settings → Privacy & Security and grant the permission to kanata. No `sudo` is required — kanata runs as a user-domain launchd agent.
- **Port conflict**: Another process is using the kubelet port. Check the log for `bind: address already in use`. Use `--kubelet-port` on `kanata create cluster` to pick a different port, or stop the conflicting process.

After granting the vmnet permission, restart the service — see [Operations Guide → Restart](operations.md#restart).

---

## Node stays NotReady or Unknown

### Node stays `NotReady`

The control plane VMs (kube-apiserver, etcd, kube-controller-manager, kube-scheduler) take **1–2 minutes** to start after the service launches. This is normal. Wait and then recheck:

```bash
kubectl --context kanata-dev get nodes
```

If the node is still `NotReady` after a few minutes:

1. Check the log for errors:
   ```bash
   tail -f /tmp/kanata-dev.log
   ```

2. Verify the apiserver is reachable — the response should be `ok`:
   ```bash
   curl -sk $(kubectl --context kanata-dev config view --minify \
     -o jsonpath='{.clusters[0].cluster.server}')/healthz
   ```
   An `ok` response confirms the apiserver is up and accepting requests. Any other output or a connection error means the control plane has not started yet.

3. Check whether CoreDNS and the other control plane pods are running:
   ```bash
   kubectl --context kanata-dev get pods -A
   ```

If the PKI or kubeconfig appears corrupted or missing, the simplest fix is to delete and recreate the cluster. `kanata create cluster` generates all certificates and kubeconfig automatically — there is no manual PKI step.

```bash
kanata delete cluster dev
kanata create cluster dev
```

### Node becomes `Unknown`

The kanata process stopped updating the node Lease. Check for a crash:

```bash
tail -f /tmp/kanata-dev.log
launchctl print gui/$(id -u)/io.kanata.kanata.dev
```

If the process has exited, restart the service — see [Operations Guide → Restart](operations.md#restart).

---

## Pod stuck in Pending

**Symptom**: A Pod stays in `Pending` and never transitions to `Running`.

**What to check**:

```bash
kubectl --context kanata-dev describe pod <pod-name>
```

**Common causes**:

- **Unsupported fields**: If the Pod spec uses a field that kanata does not support (see "Out-of-scope features" below), it will enter `Failed`, not `Pending`. But if the scheduler cannot place the Pod at all, it stays `Pending`. Check Events in the `describe` output.
- **No matching node**: If you used `nodeSelector` or taints/tolerations that do not match any node, the Pod will remain unscheduled. kanata nodes do not carry special taints — standard Pods should schedule without extra tolerations.
- **Image pull taking a long time**: The first pull of a large image can take a while. Check the log for pull progress:
  ```bash
  tail -f /tmp/kanata-dev.log
  ```

---

## Pod in CrashLoopBackOff

**Symptom**: A Pod keeps restarting and `kubectl get pod` shows `CrashLoopBackOff`.

**What to check**:

```bash
kubectl --context kanata-dev describe pod <pod-name>
```

Look at the `Last State` and `Events` sections for exit codes and failure reasons. To read the logs from the previous (crashed) container:

```bash
kubectl --context kanata-dev logs <pod-name> --previous
```

Common causes are a missing entrypoint, a configuration error the container exits on, or a failing liveness probe. Fix the Pod spec or container image, then redeploy.

---

## Pod stuck or becomes Failed

### Out-of-scope features cause Pod to fail

The following fields are not supported. Specifying them causes the Pod to enter `Failed` state and records a Warning Event:

- `hostNetwork: true`
- `hostPID: true` / `hostIPC: true`
- `privileged: true`
- `capabilities.add`
- `seccompProfile` (Pod-level and container-level)
- `seLinuxOptions` (Pod-level and container-level)
- `hostPath` volumes in user Pod specs

To find out which field is causing the failure:

```bash
kubectl --context kanata-dev describe pod <pod-name>
kubectl --context kanata-dev get events --field-selector involvedObject.name=<pod-name>
```

Remove or replace the unsupported field and redeploy.

**Note on NetworkPolicy**: NetworkPolicy objects can be created but are **accepted but not enforced — no traffic is filtered** between Pods.

**Note on PersistentVolumeClaims**: kanata includes a built-in `standard` StorageClass (provisioner `kanata.io/host-path`). PVCs that reference the `standard` StorageClass (or use no StorageClass, since `standard` is the annotated default) are provisioned automatically. No CSI driver installation is needed. If a PVC stays `Pending`, check that its `storageClassName` is either `standard` or empty, and that the provisioner is running on the control-plane node. Note: `hostPath` volumes in user Pod specs are not supported — use a PVC instead.

---

## Can't reach a Service from the host

Pod IPs are only reachable within the cluster's virtual network. To reach a workload from your Mac, use `kubectl port-forward` or declare an `extraPortMappings` entry at cluster-create time. For a full explanation of both options see [Networking → Reaching services from your Mac](networking.md#reaching-services-from-your-mac).

- `LoadBalancer` Services receive a VIP automatically, but that VIP is only reachable within the cluster. From the host, use `kubectl port-forward` or `extraPortMappings`.

---

## DNS not resolving

### In-cluster names

`<service>.<namespace>.svc.cluster.local` (and short forms like `<service>` within the same namespace) should resolve from inside Pods. If they do not:

1. Check whether CoreDNS is running:
   ```bash
   kubectl --context kanata-dev get pods -A | grep coredns
   ```

2. CoreDNS starts after the apiserver and etcd. During the first 1–2 minutes after cluster creation it may be temporarily unavailable. Pods normally recover via retry.

3. If CoreDNS is in an error state, check its logs:
   ```bash
   kubectl --context kanata-dev logs -n kube-system <coredns-pod-name>
   ```

### External names not resolving (split-horizon DNS)

External domain names (e.g. `google.com`) should resolve from within Pods. CoreDNS forwards external queries to the Mac's DNS resolvers, with `1.1.1.1` and `8.8.8.8` as fallbacks. Under normal conditions, Pods can reach external hosts by hostname without any extra configuration.

If external names are still failing, the most likely cause is a **split-horizon VPN** whose DNS resolver returns `REFUSED` for public names. CoreDNS treats `REFUSED` as a final answer and does not retry against the public fallbacks, so names that your VPN's resolver refuses will not resolve from inside Pods.

**Workarounds**:
- Disconnect the VPN, or configure it to allow external DNS queries.
- Pass values as IP literals, environment variables, or ConfigMaps so Pods do not need to resolve hostnames at all.

First confirm CoreDNS is running — if it is not, in-cluster DNS (including external forwarding) will not work regardless of VPN. See the [In-cluster names](#in-cluster-names) steps above.

---

## Frequently asked questions

### Does kanata run on Intel Macs?

No. Apple Silicon (arm64) is required. Intel Macs are not supported.

### Why does kanata require Kubernetes 1.36 or later?

kanata's kubelet uses only the WebSocket streaming protocol (`v5.channel.k8s.io`), which is the default since Kubernetes 1.36. See [Installation](installation.md) for details.

### Can Pods connect to the external internet?

Outbound connections from Pods go through a NAT gateway. Pods can reach the internet by both IP and hostname — CoreDNS forwards external queries to the Mac's DNS resolvers with a `1.1.1.1`/`8.8.8.8` fallback. Known limit: on a split-horizon VPN whose DNS returns `REFUSED` for public names, external hostname resolution can fail from inside Pods (see [External names not resolving](#external-names-not-resolving-split-horizon-dns)).

### Is etcd data persisted across restarts?

Yes — see [Operations Guide → Pod state after a service restart](operations.md#pod-state-after-a-service-restart) for the full explanation.

---

## Related documents

- [Operations Guide](operations.md) — launchd control, logs, image cache
- [Networking](networking.md) — Services, LoadBalancer, extraPortMappings, DNS
- [Configuration Reference](configuration.md) — CLI flags and cluster config YAML
