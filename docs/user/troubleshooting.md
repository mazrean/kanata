# kanata Troubleshooting

Common failure patterns and how to address them.

---

## kanata does not start

### kanata exits immediately

**Symptom**: The daemon crashes immediately after `launchctl bootstrap`. The log shows `KubernetesClient init failed`.

**Cause and remedy**:

1. The kubeconfig does not exist or the specified path is wrong.
   ```bash
   ls ~/.kube/config
   # check whether the file exists
   ```
   Specify the path explicitly with the `--kubeconfig` flag.

2. When `--bootstrap-mode on` is set, `--bootstrap-token` is not specified.
   The log shows `bootstrap-mode=on requires --bootstrap-token`. Generate a bootstrap token and pass it.

### vmnet network creation fails

The kanata log shows vmnet-related errors.

- Check whether kanata is registered with launchd. Use `launchctl print gui/$(id -u)/io.kanata.kanata.<name>` to check the status.
- vmnet operations require the `com.apple.security.virtualization` entitlement. `sudo` is not needed. kanata runs as a gui-domain user agent.
- If a macOS system permission prompt appeared on the first launch, grant permission under System Settings -> Privacy & Security.

---

## Node does not become Ready

### Node stays `NotReady` in `kubectl get nodes`

1. Check the kanata log.
   ```bash
   tail -f /tmp/kanata-<name>.log   # specify the cluster name (e.g., /tmp/kanata-dev.log)
   ```

2. Check whether the apiserver URL in kubeconfig is reachable.
   ```bash
   curl -k https://<apiserver-ip>:<port>/healthz
   ```

3. When `--control-plane on` (default) is set, check whether it is waiting for the CP static pods to start.
   It can take a few minutes for all four VMs (kube-apiserver / etcd / kube-controller-manager / kube-scheduler) to start. If the log shows `CP embedded manifests materialized`, deployment has completed.

4. Check whether the PKI directory is ready.
   ```bash
   ls ~/.kanata/pki/
   # check whether ca.crt, apiserver.crt, etc. exist
   ```
   If there is no PKI, run `e2e/cp-bootstrap.sh` to generate it.

### Node becomes `Unknown`

The kanata daemon has stopped updating the Lease (the process has crashed). Check for errors with `tail -f /tmp/kanata-<name>.log`.

---

## Pod does not start / becomes Failed

### When out-of-scope features are specified

The following features cause Pods to become `Failed` and an Event to be recorded (a kanata design limitation):

- `hostNetwork: true`
- `hostPID: true` / `hostIPC: true`
- `privileged: true`
- `capabilities` / `seccomp` / `SELinux` settings
- `hostPath` volumes
- NetworkPolicy
- CSI volumes / device plugins

```bash
# check events to identify the out-of-scope feature
kubectl describe pod <pod-name>
kubectl get events --field-selector involvedObject.name=<pod-name>
```

### GatewayVM fails to start and ClusterIP is unavailable

If the log shows `gateway VM boot failed — ClusterIP routing unavailable`, the NAT kernel image is missing or corrupted.

```bash
ls .artifacts/nat-kernel/vmlinux
# check whether the file exists

# if not, rebuild it
make build-nat-kernel
```

### DNS does not resolve

If `<svc>.<ns>` name resolution fails from within a Pod VM:

1. Check whether the CoreDNS static pod is running.
   ```bash
   kubectl get pod -A | grep coredns
   ```

2. Check whether the CoreDNS configuration directory exists.
   ```bash
   ls ~/.kanata/run/coredns/
   # check whether Corefile and cluster.hosts exist
   ```

3. CoreDNS is temporarily unavailable during the startup sequence (it starts after kube-apiserver / etcd). Pods normally recover automatically via timeout/retry.

4. CoreDNS only handles cluster-internal domains (external name resolution is not supported). The `Corefile` intentionally does not include `forward` (ADR-0011). curl to external URLs requires a separate workaround.

---

## Common pitfalls in e2e and development environments

### Double-start via launchd

**Symptom**: An error occurs on `launchctl bootstrap`, or kanata is running as 2 processes.

**Cause**: `bootstrap` was run again on an already-bootstrapped plist.

**Remedy**:
```bash
# first run bootout to deregister, then re-register (for a cluster named dev)
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

### Conflict between kindnet and kanata nodes

**Symptom**: Docker Desktop crashes, or the kind cluster's network breaks.

**Cause**: The `kindnet` CNI of the kind cluster interferes with the vmnet subnet of the kanata node.

**Remedy**: It is recommended to run e2e tests involving kanata nodes on a separate host rather than Docker Desktop. Use node selectors on kind cluster nodes or similar mechanisms to prevent kindnet from affecting kanata nodes. See ADR-0005 for details.

### kind kubelet picks up the Pod in e2e (false PASS)

**Symptom**: `kubectl get pods` shows the Pod as Running, but it is not actually running on kanata.

**Cause**: The Pod does not have `nodeSelector: type: virtual-kubelet` or a toleration for the kanata node, so the kind kubelet is scheduling the Pod.

**Remedy**: Always add the following to e2e test Pods.

```yaml
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
```

### Conflict between `--static-pod-path` and `--control-plane on`

When `--static-pod-path` is explicitly specified, the embedded CP manifest deployment is skipped even when `--control-plane on` (the default) is set. `--static-pod-path` takes the highest priority. Verify that this is the intended behavior.

---

## Frequently asked questions

### Can kanata run on an Intel Mac?

No. Apple Silicon (arm64) is required. Intel Macs are not supported.

### Can kanata connect to a Kubernetes cluster older than 1.35?

No. kanata's kubelet implementation only provides the WebSocket (`v5.channel.k8s.io`) codec and does not implement SPDY/3.1. K8s 1.36+ is required.

### Can Pods connect to the external internet?

Not at this time (M8 egress issue / ADR-0011). The `forward` directive is also omitted from CoreDNS, so external name resolution is unavailable.

### Is etcd data persisted?

Not currently. Data is lost when kanata restarts (or when the etcd static pod restarts). This is planned for a future milestone.

---

## Related documents

- [Configuration Reference](configuration.md) — complete list of CLI flags
- [Operations Guide](operations.md) — launchd operations, logs, daemon restart
- [ADR-0016 CoreDNS static pod migration](../adr/0016-coredns-static-pod.md)
- [ADR-0014 static pod mechanism and self-hosted CP](../adr/0014-static-pods-and-self-hosted-control-plane.md)
