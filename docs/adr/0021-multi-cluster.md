# ADR-0021 — Multi-cluster support (kind-compatible named clusters)

- Status: Accepted
- Date: 2026-06-19
- Deciders: mazrean

## Context

M19/M20 completed the flow from `brew install` to automatic launchd startup and kubeconfig
auto-population, but the current architecture assumes a "singleton single cluster."

Specific singleton hard-coded values:

| Item | Hard-coded value | Location |
|---|---|---|
| launchd netd label | `io.kanata.netd` | `NetdXPC/NetdXPC.swift:21`, `kanata-netd/main.swift:86` |
| launchd kanata label | `io.kanata.kanata` | `Formula/kanata.rb`, `Makefile:739` |
| netd Mach service name | `io.kanata.netd` | `NetdXPC/NetdXPC.swift:21` |
| state root | `~/.kanata/` | `KanataCommand.swift:56,81,130,134` |
| kubelet port | `10250` | `KanataCommand.swift:68` |
| pod-subnet | `192.168.210.0` (Formula) | `Formula/kanata.rb:73,113` |
| kubeconfig context name | `kanata` | `KanataCommand.swift:219` |
| kubeconfig cluster name | `kanata` | `KanataCommand.swift:219` |
| kubeconfig user name | `kanata-admin` | `KanataCommand.swift:220` |

Goal: achieve the same named-cluster operating experience as `kind`.

```
kanata create cluster dev
kanata create cluster staging
kubectl --context kanata-dev get nodes
kubectl --context kanata-staging get nodes
```

**Architecture decisions already settled (not revisited in this ADR):**

1. **Process model = 1 cluster, 1 independent process.**
   `kanata create cluster <name>` finalizes subnet assignment, per-cluster launchd labels, and the
   state directory, generates a plist, and bootstraps it with launchd.
   Each cluster has its own independent `kanata run-node --cluster <name>` process (porting today's
   `run()` body).

2. **Explicit create only.** `brew install` does not auto-generate clusters.
   The `post_install` auto-bootstrap introduced in M19/M20 is removed. Pre-generated plists are
   also unnecessary.

3. **1 cluster, 1 node (v1).** Retain the current self-hosted node==control-plane structure.
   The state model is designed not to block future multi-node support, but it is not implemented.

---

## Decision

### A. Per-cluster naming and path conventions

#### A-1. Cluster name sanitization rules

Cluster names are arbitrary strings received from the CLI. Because they are embedded in launchd
labels, file paths, and Mach service names, they are sanitized by the following rules:

- Allowed characters: `[a-z0-9-]` (lowercase alphanumeric and hyphens)
- Maximum length: 63 characters
- Must not start or end with a hyphen
- If the input does not satisfy the above, `kanata create cluster` returns an error immediately

`ClusterPaths.sanitize(name:)` is the sole sanitization function. All modules use names that
have passed through this function.

#### A-2. Per-cluster resource list

| Resource | Singleton (current) | Per-cluster format | Derived from |
|---|---|---|---|
| launchd netd label | `io.kanata.netd` | `io.kanata.netd.<name>` | `ClusterPaths.netdLabel` |
| launchd node label | `io.kanata.kanata` | `io.kanata.kanata.<name>` | `ClusterPaths.nodeLabel` |
| netd Mach service name | `io.kanata.netd` | `io.kanata.netd.<name>` | `ClusterPaths.netdServiceName` |
| state root directory | `~/.kanata/` | `~/.kanata/clusters/<name>/` | `ClusterPaths.stateDir` |
| run directory | `~/.kanata/run/` | `~/.kanata/clusters/<name>/run/` | `ClusterPaths.runDir` |
| PKI directory | `~/.kanata/pki/` | `~/.kanata/clusters/<name>/pki/` | `ClusterPaths.pkiDir` |
| static-pods directory | `~/.kanata/static-pods/` | `~/.kanata/clusters/<name>/static-pods/` | `ClusterPaths.staticPodsDir` |
| CoreDNS config directory | `<runDir>/coredns/` | `~/.kanata/clusters/<name>/run/coredns/` | `ClusterPaths.coreDNSConfigDir` |
| admin.kubeconfig | `~/.kanata/admin.kubeconfig` | `~/.kanata/clusters/<name>/admin.kubeconfig` | `ClusterPaths.adminKubeconfigPath` |
| cluster metadata | (none) | `~/.kanata/clusters/<name>/cluster.json` | `ClusterPaths.clusterMetadataPath` |
| netd plist | `share/kanata/io.kanata.netd.plist` | `~/.kanata/clusters/<name>/io.kanata.netd.<name>.plist` | `ClusterPaths.netdPlistPath` |
| node plist | `share/kanata/io.kanata.kanata.plist` | `~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist` | `ClusterPaths.nodePlistPath` |
| kubelet port | `10250` | See A-4 below | `ClusterDescriptor.kubeletPort` |
| pod subnet | `192.168.210.0` | See A-5 below | `ClusterDescriptor.subnet` |
| kubeconfig context name | `kanata` | `kanata-<name>` | `ClusterPaths.contextName` |
| kubeconfig cluster name | `kanata` | `kanata-<name>` | `ClusterPaths.kubeClusterName` |
| kubeconfig user name | `kanata-admin` | `kanata-<name>-admin` | `ClusterPaths.kubeUserName` |

**Note**: The gateway UID (`kanata-gateway`), gateway socket, and CoreDNS config dir are all
already derived from paths relative to `runDir` (`GatewayVM.swift`, `PodRuntimeImpl.swift:69`).
Once `runDir` becomes per-cluster, these are automatically isolated. No changes needed.

#### A-3. kubeconfig context/current-context

- context name: `kanata-<name>`  — corresponds to kind's `kind-<name>`
- cluster name: `kanata-<name>`
- user name: `kanata-<name>-admin`

Behavior on `create cluster`:
- Non-destructively append the `kanata-<name>` context to `~/.kube/config`
  (same logic as `KubeconfigMerger.mergeNonDestructive`)
- Do not change `current-context`

Behavior on `delete cluster`:
- Remove the `kanata-<name>` cluster / user / context entries from `~/.kube/config`
- If the deleted entry was `current-context`, set `current-context` to an empty string

#### A-4. kubelet port assignment

**Method: registry scan + smallest available port**

- Base port: `10250`
- Range: `10250 + 0` to `10250 + 99` (up to 100 clusters)
- Assignment logic: collect `kubeletPort` from all registered clusters in `ClusterRegistry`,
  scan upward from `10250`, and take the smallest unused value
- Assignment is determined at cluster creation (`create cluster`) and persisted in `cluster.json`
- Rationale: offset calculation cannot reuse "holes" left by deletions; smallest-available can

#### A-5. Subnet assignment

**Method: 192.168.<N>.0/24, N is the smallest available value in the 100–199 range**

- Range: `192.168.100.0/24` to `192.168.199.0/24`
- Assignment logic: `SubnetAllocator` collects subnets from all registered clusters,
  scans upward from N=100, and takes the smallest unused value
- Persistence: saved as `ClusterDescriptor.subnet` in `cluster.json`
  (all per-cluster values are consolidated into a single per-cluster JSON file; no separate files)
- Collision avoidance: `SubnetAllocator.allocate()` holds a full lock on `ClusterRegistry`
  while scanning (exclusivity guaranteed by actor)
- netd M14 alignment: if netd reads back the actual subnet from vmnet,
  overwrite `ClusterDescriptor.subnet` with `actualSubnet`
  (`ClusterRegistry.updateSubnet(name:actualSubnet:)`)
- Rationale: 192.168.0.0–99 is left free for existing environments. 200+ risks colliding with
  the legacy default `192.168.210.0` from M19/M20

**Note**: The existing brew install default `192.168.210.0` is not used in the new `create
cluster` path. It belonged to the M19/M20 auto-bootstrap that is being removed; all new clusters
use `192.168.1xx.0`.

---

### B. ClusterManager module API

**New module**: `Sources/ClusterManager/`

Add `.target(name: "ClusterManager", dependencies: [...])` to Package.swift.
The `kanata` target depends on `ClusterManager`, which depends on `NetdXPC`, `ControlPlane`,
and `KanataCore`.

#### B-1. ClusterDescriptor

```swift
// Sources/ClusterManager/ClusterDescriptor.swift

/// Cluster metadata persisted to disk.
/// Saved as cluster.json at ~/.kanata/clusters/<name>/cluster.json.
public struct ClusterDescriptor: Codable, Sendable {
    /// Sanitized cluster name ([a-z0-9-], up to 63 characters)
    public var name: String

    /// vmnet subnet base (e.g. "192.168.100.0")
    public var subnet: String

    /// kubelet HTTPS port (in range 10250–10349)
    public var kubeletPort: Int

    /// kubeconfig context name (= "kanata-<name>")
    public var contextName: String

    /// netd Mach service name (= "io.kanata.netd.<name>")
    public var netdServiceName: String

    /// launchd netd label (= "io.kanata.netd.<name>")
    public var netdLabel: String

    /// launchd node label (= "io.kanata.kanata.<name>")
    public var nodeLabel: String

    /// state root directory (= "~/.kanata/clusters/<name>/")
    public var stateDir: String

    /// Cluster creation timestamp (ISO 8601)
    public var createdAt: Date

    /// Cluster status
    public var status: ClusterStatus
}

public enum ClusterStatus: String, Codable, Sendable {
    case creating   // create cluster in progress
    case running    // registered with launchd; process running
    case stopped    // launchd bootout complete
    case deleting   // delete cluster in progress
}
```

#### B-2. ClusterPaths

```swift
// Sources/ClusterManager/ClusterPaths.swift

/// Pure computed properties that derive all paths, labels, and names from a cluster name.
/// No other module should hard-code paths; always go through here.
public struct ClusterPaths: Sendable {
    public let name: String   // sanitized
    private let home: String  // NSHomeDirectory()

    public init(name: String, home: String = NSHomeDirectory()) throws {
        try ClusterPaths.validate(name: name)
        self.name = name
        self.home = home
    }

    // MARK: - launchd / Mach service

    public var netdLabel: String       { "io.kanata.netd.\(name)" }
    public var nodeLabel: String       { "io.kanata.kanata.\(name)" }
    public var netdServiceName: String { "io.kanata.netd.\(name)" }

    // MARK: - Directories / file paths

    public var clustersRoot: String    { "\(home)/.kanata/clusters" }
    public var stateDir: String        { "\(clustersRoot)/\(name)" }
    public var runDir: String          { "\(stateDir)/run" }
    public var pkiDir: String          { "\(stateDir)/pki" }
    public var staticPodsDir: String   { "\(stateDir)/static-pods" }
    public var coreDNSConfigDir: String{ "\(runDir)/coredns" }
    public var adminKubeconfigPath: String { "\(stateDir)/admin.kubeconfig" }
    public var clusterMetadataPath: String { "\(stateDir)/cluster.json" }
    public var netdPlistPath: String   { "\(stateDir)/io.kanata.netd.\(name).plist" }
    public var nodePlistPath: String   { "\(stateDir)/io.kanata.kanata.\(name).plist" }

    // MARK: - kubeconfig names

    public var contextName: String     { "kanata-\(name)" }
    public var kubeClusterName: String { "kanata-\(name)" }
    public var kubeUserName: String    { "kanata-\(name)-admin" }

    // MARK: - Sanitization / validation

    /// Validates that the cluster name satisfies the naming rules.
    /// Throws ClusterNameError if it does not.
    public static func validate(name: String) throws {
        // [a-z0-9-], 1–63 characters, must not start or end with a hyphen
    }
}

public struct ClusterNameError: Error, CustomStringConvertible {
    public let description: String
}
```

#### B-3. ClusterRegistry

```swift
// Sources/ClusterManager/ClusterRegistry.swift

/// Manages ClusterDescriptors by scanning cluster.json files under ~/.kanata/clusters/.
/// The per-cluster cluster.json is the source of truth; no separate index file is kept.
/// Exclusive access is provided by the actor; concurrent multi-process access is out of scope (v1).
public actor ClusterRegistry {
    private let clustersRoot: String

    public init(clustersRoot: String = "\(NSHomeDirectory())/.kanata/clusters") {
        self.clustersRoot = clustersRoot
    }

    /// Returns ClusterDescriptors for all registered clusters.
    public func list() throws -> [ClusterDescriptor]

    /// Returns the cluster with the given name, or nil if it does not exist.
    public func get(name: String) throws -> ClusterDescriptor?

    /// Persists a new cluster. Throws ClusterRegistryError.alreadyExists if the name is taken.
    public func add(_ descriptor: ClusterDescriptor) throws

    /// Updates cluster metadata (status change, subnet override, etc.).
    public func update(_ descriptor: ClusterDescriptor) throws

    /// Removes a cluster. Deletes only cluster.json (directory removal is done by ClusterLifecycle).
    public func remove(name: String) throws
}

public enum ClusterRegistryError: Error {
    case alreadyExists(String)
    case notFound(String)
    case ioError(Swift.Error)
}
```

#### B-4. SubnetAllocator

```swift
// Sources/ClusterManager/SubnetAllocator.swift

/// Exclusively allocates subnets in the 192.168.100.0/24–192.168.199.0/24 range.
/// Depends on ClusterRegistry; inspects the subnets of all registered clusters to pick the
/// smallest available N.
public struct SubnetAllocator: Sendable {

    /// Given the set of in-use subnets (in "192.168.<N>.0" form), returns the next free subnet.
    /// Range is N=100–199. Throws SubnetExhaustedError if none is available.
    public static func allocate(usedSubnets: Set<String>) throws -> String

    /// Releases a subnet string (e.g. "192.168.105.0") (becomes unnecessary after
    /// ClusterRegistry.remove). In practice, release is automatically reflected once the cluster
    /// disappears from ClusterRegistry; this method is primarily for testing.
    public static func free(subnet: String, from usedSubnets: inout Set<String>)
}

public struct SubnetExhaustedError: Error, CustomStringConvertible {
    public let description: String
}
```

#### B-5. LaunchdManager

```swift
// Sources/ClusterManager/LaunchdManager.swift

/// Generates per-cluster plists and registers/removes them with launchd.
public struct LaunchdManager: Sendable {

    // MARK: - Plist generation

    /// Generates and returns the XML string for the netd plist.
    /// Call before writing to ClusterPaths.netdPlistPath.
    public static func netdPlistContent(
        paths: ClusterPaths,
        descriptor: ClusterDescriptor,
        netdBinaryPath: String,     // absolute path to kanata-netd
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        homeDir: String
    ) -> String

    /// Generates and returns the XML string for the node (kanata run-node) plist.
    public static func nodePlistContent(
        paths: ClusterPaths,
        descriptor: ClusterDescriptor,
        kanataBinaryPath: String,   // absolute path to kanata
        shimBinaryPath: String,
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        homeDir: String
    ) -> String

    // MARK: - launchd operations

    /// Bootstraps netd. Order: bootout then bootstrap (idempotent).
    public static func bootstrapNetd(paths: ClusterPaths, userID: uid_t) throws

    /// Bootstraps the node. Order: bootout then bootstrap (idempotent).
    public static func bootstrapNode(paths: ClusterPaths, userID: uid_t) throws

    /// Boots out netd. No-op if not registered.
    public static func bootoutNetd(paths: ClusterPaths, userID: uid_t) throws

    /// Boots out the node. No-op if not registered.
    public static func bootoutNode(paths: ClusterPaths, userID: uid_t) throws
}
```

#### B-6. Migration of existing constants

The existing constants listed below are **replaced with values derived from `ClusterPaths`**.
The constants themselves are deleted or marked `@deprecated`.

| Existing constant | File | Replacement |
|---|---|---|
| `netdServiceName = "io.kanata.netd"` | `NetdXPC/NetdXPC.swift:21` | Pass `ClusterPaths.netdServiceName` as an argument |
| `Kanata.adminKubeconfigPath` | `KanataCommand.swift:56` | `ClusterPaths.adminKubeconfigPath` |
| `Kanata.defaultKubeconfigPath` | `KanataCommand.swift:51` | No change (still used in external-cluster join mode) |
| `clusterName: "kanata"` | `KanataCommand.swift:219` | `ClusterPaths.kubeClusterName` |
| `contextName: "kanata"` | `KanataCommand.swift:219` | `ClusterPaths.contextName` |
| `userName: "kanata-admin"` | `KanataCommand.swift:220` | `ClusterPaths.kubeUserName` |

The `netdServiceName` constant used by `NetdClient.init()` is addressed by adding an
**init with an argument**:

```swift
// Added to NetdXPC.swift (the existing init() is kept for backward compatibility)
public init(serviceName: String) { ... }
```

---

### C. CLI design

#### C-1. Subcommand tree

```
kanata                              <- Kanata (AsyncParsableCommand)
├── create                          <- Create (ParsableCommand)
│   └── cluster <name> [flags]      <- CreateCluster (AsyncParsableCommand)
├── delete                          <- Delete (ParsableCommand)
│   └── cluster <name>              <- DeleteCluster (AsyncParsableCommand)
├── get                             <- Get (ParsableCommand)
│   └── clusters                    <- GetClusters (AsyncParsableCommand)
├── kubeconfig [<name>]             <- Kubeconfig (AsyncParsableCommand)
└── run-node                        <- RunNode (AsyncParsableCommand) [internal subcommand]
    --cluster <name>
    (+ existing --kernel-path / --node-name / ... flags)
```

Today's `Kanata.run()` body is ported into `RunNode.run()`.
`Kanata` itself becomes the root group with `CommandConfiguration(subcommands: [...])`.

#### C-2. kanata create cluster

```swift
struct CreateCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cluster")

    @Argument(help: "Cluster name ([a-z0-9-], max 63 chars).")
    var name: String

    // Optional: omit to have SubnetAllocator / kubelet port allocator decide automatically
    @Option(help: "Pod subnet base (default: auto-allocate from 192.168.100.0/24 range).")
    var podSubnet: String = ""

    @Option(help: "kubelet port (default: auto-allocate from 10250+).")
    var kubeletPort: Int = 0

    // Same defaults as run-node
    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ...

    @Option(help: "Path to the NAT-enabled kernel image.")
    var natKernelPath: String = ...

    @Option(help: "Directory for OCI image cache.")
    var artifactsDir: String = ...

    @Option(help: "Node name (default: hostname).")
    var nodeName: String = ProcessInfo.processInfo.hostName

    mutating func run() async throws { ... }
}
```

create cluster processing order:
1. Validate with `ClusterPaths.validate(name:)`
2. Check for duplicates with `ClusterRegistry.get(name:)`
3. Finalize subnet with `SubnetAllocator.allocate(usedSubnets:)` (skip if --pod-subnet specified)
4. Finalize kubelet port (skip if --kubelet-port specified)
5. Build `ClusterDescriptor` + persist with `ClusterRegistry.add(_:)` (status: .creating)
6. `FileManager` mkpath under stateDir
7. Generate PKI with `PKIBootstrapper.ensurePKI(...)`
8. Generate admin.kubeconfig with `AdminKubeconfig.generate(...)`
9. Append to `~/.kube/config` with `KubeconfigMerger.mergeNonDestructive(...)`
10. `LaunchdManager.netdPlistContent(...)` → write to netdPlistPath
11. `LaunchdManager.nodePlistContent(...)` → write to nodePlistPath
12. `LaunchdManager.bootstrapNetd(...)` — start netd first
13. `LaunchdManager.bootstrapNode(...)` — start node
14. `ClusterRegistry.update(...)` with status: .running
15. Print "Cluster <name> created. Use: kubectl --context kanata-<name> get nodes"

#### C-3. kanata delete cluster

```swift
struct DeleteCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cluster")

    @Argument(help: "Cluster name to delete.")
    var name: String

    @Flag(help: "Skip confirmation prompt.")
    var force: Bool = false
}
```

delete cluster processing order:
1. Confirm existence with `ClusterRegistry.get(name:)` (error if not found)
2. Show confirmation prompt unless `--force`
3. `ClusterRegistry.update(...)` with status: .deleting
4. `LaunchdManager.bootoutNode(...)` — stop node first
5. `LaunchdManager.bootoutNetd(...)` — stop netd
6. Remove `kanata-<name>` entries from `~/.kube/config` (add a remove API to KubeconfigMerger)
7. `FileManager.removeItem(at: stateDir)` to delete the entire state directory
8. `ClusterRegistry.remove(name:)` to delete metadata

#### C-4. kanata get clusters

```swift
struct GetClusters: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "clusters")

    @Flag(name: .long, help: "Output as JSON.")
    var json: Bool = false
}
```

Default output format:
```
NAME        STATUS    KUBELET-PORT  SUBNET           CONTEXT
dev         running   10250         192.168.100.0    kanata-dev
staging     running   10251         192.168.101.0    kanata-staging
```

#### C-5. kanata kubeconfig

```swift
struct Kubeconfig: AsyncParsableCommand {
    @Argument(help: "Cluster name (default: list all kanata contexts).")
    var name: String?

    @Flag(help: "Merge into ~/.kube/config (non-destructive).")
    var merge: Bool = false
}
```

With no argument: re-merge all kanata contexts into `~/.kube/config` (idempotent).
With `<name>`: print the admin.kubeconfig for the specified cluster to stdout.

#### C-6. kanata run-node (internal subcommand)

```swift
struct RunNode: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run-node",
        // Mark as internal; hide from `kanata --help`
        shouldDisplay: false
    )

    @Option(help: "Cluster name (required).")
    var cluster: String

    // All existing Kanata flags are ported as-is (maintaining backward compatibility)
    @Option var kernelPath: String = ...
    @Option var nodeName: String = ...
    @Option var kubeletPort: Int = 10250
    @Option var netdService: String = "io.kanata.netd"
    @Option var runDir: String = ...
    @Option var podSubnet: String = ...
    // ... and so on ...

    mutating func run() async throws {
        // Port today's Kanata.run() body here as-is
        // Load ClusterDescriptor and use it to override flag defaults
        // (values explicitly passed in plist ProgramArguments take precedence)
    }
}
```

When `run-node` loads `ClusterDescriptor`: immediately after startup, call
`ClusterRegistry.get(cluster:)` and load `descriptor.subnet` / `descriptor.kubeletPort` / all
paths. Values explicitly set in the plist's `ProgramArguments` can override these (backward
compatibility).

---

### D. launchd lifecycle

#### D-1. Plist templates

**netd plist** (`io.kanata.netd.<name>.plist`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>io.kanata.netd.{{NAME}}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{{NETD_BINARY}}</string>
        <string>--subnet</string>
        <string>{{SUBNET}}</string>
        <string>--mask</string>
        <string>255.255.255.0</string>
    </array>
    <key>MachServices</key>
    <dict>
        <key>io.kanata.netd.{{NAME}}</key>
        <true/>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/kanata-netd-{{NAME}}.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/kanata-netd-{{NAME}}.log</string>
</dict>
</plist>
```

**node plist** (`io.kanata.kanata.<name>.plist`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>io.kanata.kanata.{{NAME}}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{{KANATA_BINARY}}</string>
        <string>run-node</string>
        <string>--cluster</string>
        <string>{{NAME}}</string>
        <string>--kernel-path</string>
        <string>{{KERNEL_PATH}}</string>
        <string>--nat-kernel-path</string>
        <string>{{NAT_KERNEL_PATH}}</string>
        <string>--shim-binary</string>
        <string>{{SHIM_BINARY}}</string>
        <string>--artifacts-dir</string>
        <string>{{ARTIFACTS_DIR}}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/kanata-{{NAME}}.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/kanata-{{NAME}}.log</string>
    <key>WorkingDirectory</key>
    <string>{{STATE_DIR}}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>{{HOME_DIR}}</string>
    </dict>
</dict>
</plist>
```

**Note**: Per-cluster values such as `--pod-subnet`, `--kubelet-port`, and `--run-dir` are loaded
directly from `ClusterDescriptor` inside `run-node`, so they are not included in the plist's
`ProgramArguments`. This allows values to be changed by updating `cluster.json` alone, without
regenerating the plist.

#### D-2. bootstrap/bootout order

**create**:
1. Write the netd plist
2. Write the node plist
3. `launchctl bootstrap gui/<UID> <netd-plist>` — start netd first (advertise Mach service first)
4. `launchctl bootstrap gui/<UID> <node-plist>` — start node

**delete**:
1. `launchctl bootout gui/<UID> <node-plist>` — stop node first
2. `launchctl bootout gui/<UID> <netd-plist>` — stop netd
3. Plist files are removed when stateDir is deleted

**Idempotency**: attempt bootout before bootstrap (equivalent to `2>/dev/null || true`).

#### D-3. Relationship with brew install

`brew install` **does not generate plists**. `post_install` only creates the `var/kanata/`
directory. Because the cluster name is not known at install time, plists are generated for the
first time during `create cluster`.

The `launchctl bootstrap` call in the M19/M20 `post_install` is **removed**.

---

### E. Values that need to change in PKI / kubeconfig / CP manifests

The hard-coded values below are changed to per-cluster parameters.

#### E-1. PKIBootstrapper

Current:
```swift
PKIBootstrapper.ensurePKI(pkiDir: cpPkiDir, apiserverIP: apiserverIP, etcdIP: etcdIP, logger: logger)
```

Changes:
- `pkiDir` is passed from `ClusterPaths.pkiDir` (no change; already externalized as an argument)
- The CA CN `"kubernetes"` remains common across all clusters (no change needed)
- The existing logic that derives `.2`/`.3` from the subnet for `apiserverIP` / `etcdIP` is kept

No changes required. Once `pkiDir` becomes per-cluster, isolation is automatic.

#### E-2. AdminKubeconfig

Current:
```swift
AdminKubeconfig.generate(
    pkiDir: cpPkiDir,
    apiserverIP: apiserverIP,
    outPath: Kanata.adminKubeconfigPath,   // hard-coded "~/.kanata/admin.kubeconfig"
    clusterName: "kanata",                  // hard-coded
    contextName: "kanata",                  // hard-coded
    userName: "kanata-admin",               // hard-coded
    logger: logger
)
```

After:
```swift
AdminKubeconfig.generate(
    pkiDir: paths.pkiDir,
    apiserverIP: apiserverIP,
    outPath: paths.adminKubeconfigPath,
    clusterName: paths.kubeClusterName,    // "kanata-<name>"
    contextName: paths.contextName,        // "kanata-<name>"
    userName: paths.kubeUserName,          // "kanata-<name>-admin"
    logger: logger
)
```

The **signature of `AdminKubeconfig.generate` does not change**. The caller passes values from
`ClusterPaths`.

#### E-3. KubeconfigMerger

`mergeNonDestructive` is unchanged.
**Added API**: add `removeCluster(name:from:logger:)` for deletion.

```swift
// Added to KubeconfigMerger
public static func removeCluster(
    contextName: String,
    clusterName: String,
    userName: String,
    from kubeconfigPath: String,
    logger: Logger
) throws
```

#### E-4. ControlPlaneStaticPods / manifest templates

Hard-coded values in the current manifest templates:

| Item | Current value | After |
|---|---|---|
| `--service-cluster-ip-range` | `10.96.0.0/12` | Stored as a field on `ClusterDescriptor` (fixed at `10.96.0.0/12` in v1; parameterized for future extension) |
| `--cluster-domain` | `cluster.local` | Same (fixed in v1) |
| `--etcd-servers` URL | fixed `etcd` IP | Existing logic that derives `.3` from the per-cluster subnet is maintained |
| `clusterDNS` | `10.96.0.10` | `ClusterDescriptor.clusterDNS` (fixed at `10.96.0.10` in v1) |

In v1, `serviceCIDR`, `clusterDomain`, and `clusterDNS` are fixed at `10.96.0.0/12` /
`cluster.local` / `10.96.0.10` for all clusters. Fields are added to `ClusterDescriptor` to
allow future extension, but they cannot be changed in v1.

**The only values that need to change are `pkiDir` / `apiserverIP` / `etcdIP` / `coreDNSIP` /
`coreDNSConfigDir`.** These are already externalized as arguments to
`ControlPlaneStaticPods.Parameters`; passing them from `ClusterPaths` is sufficient. No signature
change to `ControlPlaneStaticPods.materialize` is needed.

#### E-5. NetdXPC / NetdClient

```swift
// Changes to NetdXPC.swift
// Existing: public let netdServiceName = "io.kanata.netd"
// Keep but add @deprecated annotation

// Added to NetdClient
public init(serviceName: String) {
    let conn = xpc_connection_create_mach_service(serviceName, nil, 0)
    xpc_connection_set_event_handler(conn) { _ in }
    xpc_connection_activate(conn)
    self.connection = conn
}
```

Replace the `netdServiceName` reference in `kanata-netd/main.swift` with a `--netd-service` CLI
argument:
```swift
// Mach service name advertised by kanata-netd at startup
@Option(help: "Mach service name to advertise.")
var netdService: String = "io.kanata.netd"  // backward-compatible default
```

`PodRuntimeImpl` already receives `netdService: String` as an argument, so no changes needed
(`PodRuntimeImpl.swift:68`).

---

### F. Work breakdown

14 work items sorted by dependency order. Items that can run in parallel are listed in the same
group.

#### Group 0 — Foundation (all items depend on this)

**F-0: ClusterManager module skeleton + ClusterPaths**
- Owner: (1 dedicated person)
- Files: `Sources/ClusterManager/` (new), `Package.swift`
- Deliverables: implement `ClusterPaths`, `ClusterNameError`, `ClusterDescriptor`,
  `ClusterStatus`, and register the `ClusterManager` target in `Package.swift`
- Dependencies: none
- Public API: `ClusterPaths.init(name:home:)`, `ClusterPaths.validate(name:)`,
  `ClusterDescriptor`

**Package.swift is exclusively managed by this owner. All other F-N owners must request
dependency additions from the F-0 owner via PR.**

---

#### Group 1 — Registry + allocator (after F-0)

**F-1: ClusterRegistry**
- Owner: (1 dedicated person)
- Files: `Sources/ClusterManager/ClusterRegistry.swift`
- Deliverables: `ClusterRegistry` actor (list/get/add/update/remove), Codable serialization of
  cluster.json
- Dependencies: F-0
- Public API: all public methods of `ClusterRegistry`

**F-2: SubnetAllocator + kubelet port allocator**
- Owner: (1 dedicated person)
- Files: `Sources/ClusterManager/SubnetAllocator.swift`
- Deliverables: `SubnetAllocator.allocate(usedSubnets:)`, port allocator logic
- Dependencies: F-0
- Public API: `SubnetAllocator.allocate(usedSubnets:)`

These two items can run in parallel after F-0.

---

#### Group 2 — launchd + KubeconfigMerger extension (after F-1)

**F-3: LaunchdManager**
- Owner: (1 dedicated person)
- Files: `Sources/ClusterManager/LaunchdManager.swift`
- Deliverables: `LaunchdManager.netdPlistContent(...)`, `LaunchdManager.nodePlistContent(...)`,
  bootstrap/bootout wrapper functions
- Dependencies: F-0, F-1
- Public API: all public static methods of `LaunchdManager`

**F-4: KubeconfigMerger extension (removeCluster)**
- Owner: (1 dedicated person)
- Files: `Sources/ControlPlane/KubeconfigMerger.swift`
- Deliverables: `KubeconfigMerger.removeCluster(contextName:clusterName:userName:from:logger:)`
- Dependencies: F-0 (uses ClusterPaths as argument type)
- Public API: addition of `removeCluster(...)`

**F-5: NetdXPC / kanata-netd service name parameterization**
- Owner: (1 dedicated person)
- Files: `Sources/NetdXPC/NetdXPC.swift`, `Sources/kanata-netd/main.swift`
- Deliverables: add `NetdClient.init(serviceName:)`, add `--netd-service` flag to `kanata-netd`
- Dependencies: F-0
- Public API: `NetdClient.init(serviceName:)`, add `@available(*, deprecated)` to `netdServiceName`

F-3/F-4/F-5 in group 2 can run in parallel after F-1 (F-4 and F-5 do not require F-1, so they
can start after F-0).

---

#### Group 3 — CLI + run-node refactor (after F-1/F-2/F-3)

**F-6: RunNode subcommand (KanataCommand.swift refactor)**
- Owner: (1 dedicated person; no one else touches this file)
- Files: `Sources/kanata/KanataCommand.swift`
- Deliverables: change `Kanata` to a root group, port the existing `run()` into `RunNode.run()`.
  Add `--cluster` flag. Load `ClusterDescriptor` and inject it into each path.
- Dependencies: F-0, F-1, F-3, F-5
- Public API: none (executable binary)

**KanataCommand.swift is exclusively managed by this owner.**

**F-7: CreateCluster / DeleteCluster / GetClusters / Kubeconfig subcommands**
- Owner: (1 dedicated person)
- Files: `Sources/kanata/Commands/CreateCluster.swift` (new),
  `Sources/kanata/Commands/DeleteCluster.swift` (new),
  `Sources/kanata/Commands/GetClusters.swift` (new),
  `Sources/kanata/Commands/Kubeconfig.swift` (new)
- Deliverables: implementations of each subcommand
- Dependencies: F-0, F-1, F-2, F-3, F-4, F-6
- Public API: none (executable binary)

F-6 and F-7 can run in parallel if F-7 only touches files other than `KanataCommand.swift`, but
appending to the `subcommands:` list in `Kanata` requires F-6 to be complete first.

---

#### Group 4 — Formula/Makefile update (after F-7)

**F-8: Formula/kanata.rb update (remove post_install)**
- Owner: (1 dedicated person; no one else touches this file)
- Files: `Formula/kanata.rb`
- Deliverables: remove launchd bootstrap from `post_install`; update caveats to reflect the new CLI
- Dependencies: F-7
- Public API: none

**Formula/kanata.rb is exclusively managed by this owner.**

**F-9: Makefile update**
- Owner: (1 dedicated person; no one else touches this file)
- Files: `Makefile`
- Deliverables: update `kanata-install` / `netd-install` targets to call the new CLI
  (`kanata create cluster`), or define them separately as a developer-only `make install-dev`
  and deprecate the existing targets.
- Dependencies: F-7

**Makefile is exclusively managed by this owner.**

---

#### Group 5 — Tests + e2e update (after F-6/F-7)

**F-10: ClusterManager unit tests**
- Owner: (1 dedicated person)
- Files: `Tests/ClusterManagerTests/` (new)
- Deliverables: unit tests for `ClusterPaths`, `ClusterRegistry`, `SubnetAllocator`,
  `LaunchdManager`
- Dependencies: F-0, F-1, F-2, F-3

**F-11: ControlPlane test update**
- Owner: (1 dedicated person)
- Files: `Tests/ControlPlaneTests/`
- Deliverables: update `PKIBootstrapper`, `AdminKubeconfig`, `KubeconfigMerger` tests to use
  per-cluster paths (`ClusterPaths`); add `removeCluster` tests
- Dependencies: F-0, F-4

**F-12: e2e script update**
- Owner: (1 dedicated person)
- Files: `e2e/*.sh`
- Deliverables: update e2e to use `kanata create cluster <name>` / `kanata delete cluster <name>`.
  Retain the external-cluster join mode with explicit `--kubeconfig` (regression prevention).
- Dependencies: F-7

---

#### Group 6 — ADR / docs update

**F-13: Add Superseded note to ADR-0015 / ADR-0017**
- Owner: (1 dedicated person)
- Files: `docs/adr/0015-homebrew-release-distribution.md`,
  `docs/adr/0017-context-autogen.md`,
  `docs/user/installation.md` (update)
- Deliverables: record deprecations and changes; write user-facing description of the new CLI
- Dependencies: F-7

---

#### Hot-spot files (require a single exclusive owner)

| File | Reason | Owner |
|---|---|---|
| `Sources/kanata/KanataCommand.swift` | Changes the entire structure of the CLI root; all subcommands are indirectly affected | F-6 owner |
| `Package.swift` | Adding targets / dependencies affects everyone | F-0 owner |
| `Makefile` | Changes to `kanata-install` / `netd-install` targets directly impact the developer workflow | F-9 owner |
| `Formula/kanata.rb` | post_install changes directly impact brew users | F-8 owner |

---

### G. Backward compatibility / regression notes

#### G-1. Retaining external-cluster join mode

When `kanata run-node --cluster <name>` cannot find a `ClusterDescriptor` (i.e. `--cluster` is
not specified or the old `kanata` is invoked directly), it **falls back to external-cluster join
mode** and prefers the `--kubeconfig` flag.

e2e scripts (such as `e2e-m13.sh`) pass `--kubeconfig` explicitly, so they always enter
external-cluster join mode. This path is fully backward-compatible with M1–M20.

#### G-2. Impact on existing ControlPlaneTests

Signatures for `PKIBootstrapper`, `AdminKubeconfig`, `KubeconfigMerger`, and
`ControlPlaneStaticPods` are not changed. Tests only need to update the paths they pass to use
`ClusterPaths`-based paths. Existing tests are updated as a batch in **F-11** and must not
regress before F-4 lands.

#### G-3. Backward compatibility of netd Mach service name

The `netdServiceName = "io.kanata.netd"` constant is kept (deprecated annotation only).
Setting the default value of the `--netd-service` flag in `kanata-netd` to `"io.kanata.netd"`
allows existing `make netd-install` plists to continue working without modification.

#### G-4. Self-host detection logic

The current `isSelfHostMode` check (`controlPlane == "on" && kubeconfig == defaultKubeconfigPath`)
is changed when ported to `RunNode`: **if `--cluster` is specified, always enter self-host mode**.
When `--cluster` is not specified and the old flag set is used, the existing logic is preserved.

#### G-5. M14 netd subnet alignment

Occurrences of `queryNetdSubnet()` that call `NetdClient()` with the default constructor are
changed to `NetdClient(serviceName: paths.netdServiceName)`.
Only `KanataCommand.swift` is affected (handled by the F-6 owner).

---

## Consequences

- After `brew install`, a cluster no longer starts automatically. Users must run
  `kanata create cluster <name>`.
- Multiple clusters can run as independent processes on the same host, switchable with
  `kubectl --context kanata-<name>`.
- Named clusters enable purpose-specific cluster management (e.g. `dev` / `staging` / `ci`).
- `ClusterPaths` becomes the sole source of path derivation, eliminating hard-coded paths and
  labels.
- Adding the `ClusterManager` target to `Package.swift` slightly increases build time.
- The directory structure under `~/.kanata/clusters/` is fixed as the v1 persistence format.
  Future schema changes are handled by Codable migration of `ClusterDescriptor`.
- e2e tests (with explicit `--kubeconfig`) are not affected by the regression.
- Existing users with the M19/M20 singleton launchd registration (label `io.kanata.kanata`) will
  need a migration procedure, which is documented explicitly (handled in F-13).
