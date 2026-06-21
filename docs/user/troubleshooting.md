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

After granting the vmnet permission, restart the service:

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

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

Restart the service if the process has exited:

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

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

## Pod stuck or becomes Failed

### Out-of-scope features cause Pod to fail

The following fields are not supported. Specifying them causes the Pod to enter `Failed` state and records a Warning Event:

- `hostNetwork: true`
- `hostPID: true` / `hostIPC: true`
- `privileged: true`
- `capabilities.add`
- `seccompProfile`
- `seLinuxOptions`
- `hostPath` volumes (outside of static pods)

To find out which field is causing the failure:

```bash
kubectl --context kanata-dev describe pod <pod-name>
kubectl --context kanata-dev get events --field-selector involvedObject.name=<pod-name>
```

Remove or replace the unsupported field and redeploy.

**Note on NetworkPolicy**: NetworkPolicy objects can be created but are **silently ignored** — they have no effect. Network traffic is not filtered between Pods.

**Note on PersistentVolumeClaims**: kanata includes a built-in `standard` StorageClass (provisioner `kanata.io/host-path`). PVCs that reference the `standard` StorageClass (or use no StorageClass, since `standard` is the annotated default) are provisioned automatically. No CSI driver installation is needed. If a PVC stays `Pending`, check that its `storageClassName` is either `standard` or empty, and that the provisioner is running on the control-plane node. Note: `volumes[].hostPath` in a user Pod spec is still unsupported — use a PVC instead.

---

## Can't reach a Service from the host

Pod IPs are only reachable within the cluster's virtual network. To reach a workload from your Mac:

- Use a `NodePort` or `LoadBalancer` Service, and map the port to your host using `extraPortMappings` in the cluster config. Port mappings must be declared per node in the `nodes[]` list:

  ```yaml
  # cluster.yaml
  kind: Cluster
  apiVersion: kind.x-k8s.io/v1alpha4
  nodes:
    - role: control-plane
      extraPortMappings:
        - containerPort: 30080   # NodePort value
          hostPort: 8080         # port on your Mac
  ```

  Then access the service at `localhost:8080`.

- `LoadBalancer` Services receive a VIP automatically, but that VIP is only reachable within the cluster. From the host, still use `extraPortMappings`.

See [Networking](networking.md) for a full explanation of how to reach services from the host.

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

### External names not available

External domain names (e.g. `google.com`) **never resolve from within Pods**. CoreDNS is intentionally configured without an external forwarder. There is no in-cluster workaround. As a practical alternative, Pods can still reach external hosts by IP address directly — use IP literals in your workload config, or resolve names on the host and pass them in as environment variables or ConfigMaps.

---

## Frequently asked questions

### Does kanata run on Intel Macs?

No. Apple Silicon (arm64) is required. Intel Macs are not supported.

### Why does kanata require Kubernetes 1.36 or later?

kanata's kubelet implementation uses the WebSocket protocol (`v5.channel.k8s.io`) for exec, attach, and log streaming. It does not implement the older SPDY/3.1 protocol. Kubernetes 1.36 is the first version where the apiserver uses WebSocket by default for these operations, which is why 1.36+ is required.

### Can Pods connect to the external internet?

Outbound TCP connections from Pods go through a NAT gateway and can reach the internet by IP address. However, **external DNS resolution is not available** — CoreDNS does not forward queries for names outside the cluster. Workloads that need to connect to external services by hostname will not be able to resolve those names from within the cluster.

### Is etcd data persisted across restarts?

Yes. etcd's data directory is backed by a host-path volume at `~/.kanata/clusters/<name>/storage/etcd-data/`. When the kanata service restarts — whether after a host reboot (launchd starts it automatically via `RunAtLoad`) or a manual `launchctl bootstrap` — etcd reads from that directory and restores previous state. Kubernetes objects such as Deployments, Services, and ConfigMaps are recovered automatically.

Note: **deleting a cluster** with `kanata delete cluster` removes the state directory and all data permanently. There is no built-in backup mechanism.

### How is kanata different from kind?

| | kanata | kind |
|---|---|---|
| Container runtime | Apple Containerization microVMs (no Docker) | Docker containers |
| Isolation | VM-level per Pod | process-level (container) |
| Docker Desktop needed | No | Yes |
| macOS version | macOS 26 (Tahoe) + Apple Silicon only | any OS / any arch |
| Persistent etcd | Yes (host-path) | No (by default) |
| Multinode | Yes (same host) | Yes (same host) |

The main reason to choose kanata: you want real microVM isolation per Pod without installing Docker Desktop, on an Apple Silicon Mac.

---

## Related documents

- [Operations Guide](operations.md) — launchd control, logs, image cache
- [Networking](networking.md) — Services, LoadBalancer, extraPortMappings, DNS
- [Configuration Reference](configuration.md) — CLI flags and cluster config YAML
