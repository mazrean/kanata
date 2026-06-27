// Sources/StorageController/MetricsServerApplier.swift
//
// Deploys the upstream metrics-server (registry.k8s.io/metrics-server) into kube-system
// and registers the metrics.k8s.io/v1beta1 APIService so that `kubectl top nodes` and
// `kubectl top pods` work.
//
// Why metrics-server as a Pod (not in-process):
//   The kubelet /metrics/resource endpoint is already fully implemented and wired in kanata.
//   metrics-server just needs to scrape it and serve the aggregated metrics.k8s.io API.
//   Using the upstream binary is far less code than reimplementing NodeMetrics/PodMetrics REST.
//
// Objects created (all idempotent — create-or-ignore-if-exists):
//   1. ServiceAccount        kube-system/metrics-server
//   2. ClusterRole           system:metrics-server
//   3. ClusterRoleBinding    system:metrics-server
//   4. ClusterRoleBinding    metrics-server:system:auth-delegator
//   5. RoleBinding           metrics-server-auth-reader (kube-system)
//   6. Service               kube-system/metrics-server
//   7. Deployment            kube-system/metrics-server
//   8. APIService            v1beta1.metrics.k8s.io
//
// Wiring in KanataCommand (isSelfHostMode block):
//   let msApplier = MetricsServerApplier(client: kubeClient, version: cpMetricsServerVersion, logger: …)
//   try await msApplier.apply()

import Foundation
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - MetricsServerApplier

/// Applies the metrics-server Deployment + supporting RBAC + APIService to the cluster.
///
/// All operations are idempotent (create-or-ignore-if-exists / 409 treated as success).
/// Retries indefinitely on connectivity errors (apiserver not yet reachable) with exponential
/// backoff, then returns once all objects are either newly created or already present.
///
/// Example (wiring):
/// ```swift
/// let applier = MetricsServerApplier(client: kubeClient, version: "v0.7.2", logger: logger)
/// try await applier.apply()
/// ```
public actor MetricsServerApplier {

    // MARK: - Constants

    /// Namespace where metrics-server lives.
    public static let namespace = "kube-system"
    /// Name used for the ServiceAccount, Deployment, Service, and most RBAC objects.
    public static let name = "metrics-server"
    /// Default image version.
    public static let defaultVersion = "v0.7.2"

    // MARK: - Dependencies

    private let client: KubernetesClient
    private let version: String
    private let logger: Logger

    // MARK: - Retry parameters

    private let baseDelaySec: Double = 5
    private let maxDelaySec: Double = 30

    // MARK: - init

    /// - Parameters:
    ///   - client:  The cluster-admin KubernetesClient (already connected).
    ///   - version: Image tag for `registry.k8s.io/metrics-server/metrics-server` (e.g. "v0.7.2").
    ///   - logger:  Logger (label recommended: `"kanata.metrics-server"`).
    public init(client: KubernetesClient, version: String = defaultVersion, logger: Logger) {
        self.client = client
        self.version = version
        self.logger = logger
    }

    // MARK: - Public API

    /// Creates all metrics-server objects when absent.
    ///
    /// Retries on connectivity errors with exponential backoff (5 s → 30 s cap).
    /// Returns as soon as all objects exist. Cancels cleanly when the enclosing Task is cancelled.
    ///
    /// - Throws: Logic errors (4xx other than 404/409). Never throws on transient connectivity issues.
    public func apply() async throws {
        var failures = 0
        while !Task.isCancelled {
            do {
                try await applyOnce()
                return
            } catch {
                if Task.isCancelled { return }
                if isConnectivityError(error) {
                    failures += 1
                    let delay = min(baseDelaySec * pow(2.0, Double(failures - 1)), maxDelaySec)
                    logger.info(
                        "MetricsServerApplier: apiserver not reachable, will retry",
                        metadata: [
                            "attempt": .stringConvertible(failures),
                            "delaySeconds": .stringConvertible(Int(delay)),
                        ]
                    )
                    try? await Task.sleep(for: .seconds(Int(delay)))
                } else {
                    throw error
                }
            }
        }
    }

    // MARK: - Private: one attempt

    private func applyOnce() async throws {
        try await applyServiceAccount()
        try await applyClusterRole()
        try await applyClusterRoleBinding()
        try await applyAuthDelegatorCRB()
        try await applyAuthReaderRoleBinding()
        try await applyService()
        try await applyDeployment()
        try await applyAPIService()
        logger.info(
            "MetricsServerApplier: all objects applied",
            metadata: ["version": .string(version)]
        )
    }

    // MARK: - Object appliers

    private func applyServiceAccount() async throws {
        let sa = core.v1.ServiceAccount(
            metadata: meta.v1.ObjectMeta(
                labels: ["k8s-app": Self.name],
                name: Self.name,
                namespace: Self.namespace
            )
        )
        do {
            _ = try await client.serviceAccounts.get(in: .namespace(Self.namespace), name: Self.name)
            logger.debug("MetricsServerApplier: ServiceAccount already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("ServiceAccount") {
                _ = try await self.client.serviceAccounts.create(
                    inNamespace: .namespace(Self.namespace), sa
                )
            }
        }
    }

    private func applyClusterRole() async throws {
        let cr = rbac.v1.ClusterRole(
            metadata: meta.v1.ObjectMeta(
                labels: ["k8s-app": Self.name],
                name: "system:\(Self.name)"
            ),
            rules: [
                // Allow read access to node metrics and resource stats
                rbac.v1.PolicyRule(
                    apiGroups: [""],
                    resources: ["nodes/metrics"],
                    verbs: ["get"]
                ),
                rbac.v1.PolicyRule(
                    apiGroups: [""],
                    resources: ["pods", "nodes"],
                    verbs: ["get", "list", "watch"]
                ),
                rbac.v1.PolicyRule(
                    apiGroups: [""],
                    resources: ["nodes/stats"],
                    verbs: ["get"]
                ),
            ]
        )
        do {
            _ = try await client.rbacV1.clusterRoles.get(name: "system:\(Self.name)")
            logger.debug("MetricsServerApplier: ClusterRole already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("ClusterRole") {
                _ = try await self.client.rbacV1.clusterRoles.create(cr)
            }
        }
    }

    private func applyClusterRoleBinding() async throws {
        let crbName = "system:\(Self.name)"
        let subject = rbac.v1.Subject(
            kind: "ServiceAccount",
            name: Self.name,
            namespace: Self.namespace
        )
        let crb = rbac.v1.ClusterRoleBinding(
            metadata: meta.v1.ObjectMeta(
                labels: ["k8s-app": Self.name],
                name: crbName
            ),
            roleRef: rbac.v1.RoleRef(
                kind: "ClusterRole",
                apiGroup: "rbac.authorization.k8s.io",
                name: "system:\(Self.name)"
            ),
            subjects: [subject]
        )
        do {
            _ = try await client.rbacV1.clusterRoleBindings.get(name: crbName)
            logger.debug("MetricsServerApplier: ClusterRoleBinding already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("ClusterRoleBinding") {
                _ = try await self.client.rbacV1.clusterRoleBindings.create(crb)
            }
        }
    }

    private func applyAuthDelegatorCRB() async throws {
        let crbName = "\(Self.name):system:auth-delegator"
        let subject = rbac.v1.Subject(
            kind: "ServiceAccount",
            name: Self.name,
            namespace: Self.namespace
        )
        let crb = rbac.v1.ClusterRoleBinding(
            metadata: meta.v1.ObjectMeta(
                labels: ["k8s-app": Self.name],
                name: crbName
            ),
            roleRef: rbac.v1.RoleRef(
                kind: "ClusterRole",
                apiGroup: "rbac.authorization.k8s.io",
                name: "system:auth-delegator"
            ),
            subjects: [subject]
        )
        do {
            _ = try await client.rbacV1.clusterRoleBindings.get(name: crbName)
            logger.debug("MetricsServerApplier: auth-delegator ClusterRoleBinding already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("auth-delegator ClusterRoleBinding") {
                _ = try await self.client.rbacV1.clusterRoleBindings.create(crb)
            }
        }
    }

    /// RoleBinding `metrics-server-auth-reader` in kube-system.
    ///
    /// Binds the metrics-server ServiceAccount to the apiserver-bootstrapped Role
    /// `extension-apiserver-authentication-reader`, granting `get` on the
    /// `extension-apiserver-authentication` configmap. Without this, metrics-server panics at
    /// startup ("cannot get resource configmaps … extension-apiserver-authentication is forbidden"),
    /// CrashLoops, and its APIService goes Available=False (MissingEndpoints).
    private func applyAuthReaderRoleBinding() async throws {
        let rbName = "\(Self.name)-auth-reader"
        let subject = rbac.v1.Subject(
            kind: "ServiceAccount",
            name: Self.name,
            namespace: Self.namespace
        )
        let rb = rbac.v1.RoleBinding(
            metadata: meta.v1.ObjectMeta(
                labels: ["k8s-app": Self.name],
                name: rbName,
                namespace: Self.namespace
            ),
            roleRef: rbac.v1.RoleRef(
                kind: "Role",
                apiGroup: "rbac.authorization.k8s.io",
                name: "extension-apiserver-authentication-reader"
            ),
            subjects: [subject]
        )
        do {
            _ = try await client.rbacV1.roleBindings.get(in: .namespace(Self.namespace), name: rbName)
            logger.debug("MetricsServerApplier: auth-reader RoleBinding already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("auth-reader RoleBinding") {
                _ = try await self.client.rbacV1.roleBindings.create(
                    inNamespace: .namespace(Self.namespace), rb
                )
            }
        }
    }

    private func applyService() async throws {
        let svcTargetPort: IntOrString = 4443
        let svc = core.v1.Service(
            metadata: meta.v1.ObjectMeta(
                labels: ["k8s-app": Self.name],
                name: Self.name,
                namespace: Self.namespace
            ),
            spec: core.v1.ServiceSpec(
                ports: [
                    core.v1.ServicePort(
                        name: "https",
                        port: 443,
                        targetPort: svcTargetPort
                    )
                ],
                selector: ["k8s-app": Self.name]
            )
        )
        do {
            _ = try await client.services.get(in: .namespace(Self.namespace), name: Self.name)
            logger.debug("MetricsServerApplier: Service already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("Service") {
                _ = try await self.client.services.create(inNamespace: .namespace(Self.namespace), svc)
            }
        }
    }

    private func applyDeployment() async throws {
        let deployment = buildDeployment()
        do {
            _ = try await client.appsV1.deployments.get(
                in: .namespace(Self.namespace), name: Self.name
            )
            logger.debug("MetricsServerApplier: Deployment already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("Deployment") {
                _ = try await self.client.appsV1.deployments.create(
                    inNamespace: .namespace(Self.namespace), deployment
                )
            }
        }
    }

    /// Builds the metrics-server Deployment object. Extracted for type-inference clarity.
    private func buildDeployment() -> apps.v1.Deployment {
        let imageRef = "registry.k8s.io/metrics-server/metrics-server:\(version)"
        let labels: [String: String] = ["k8s-app": Self.name]

        let containerArgs: [String] = [
            "--cert-dir=/tmp",
            "--secure-port=4443",
            "--kubelet-preferred-address-types=InternalIP",
            "--kubelet-use-node-status-port",
            "--kubelet-insecure-tls",
            "--metric-resolution=15s",
        ]
        let port4443: IntOrString = 4443
        let livenessProbe = core.v1.Probe(
            failureThreshold: 3,
            httpGet: core.v1.HTTPGetAction(path: "/livez", port: port4443, scheme: "HTTPS"),
            initialDelaySeconds: 0,
            periodSeconds: 10
        )
        let readinessProbe = core.v1.Probe(
            failureThreshold: 3,
            httpGet: core.v1.HTTPGetAction(path: "/readyz", port: port4443, scheme: "HTTPS"),
            initialDelaySeconds: 20,
            periodSeconds: 10
        )
        let containerPorts: [core.v1.ContainerPort] = [
            core.v1.ContainerPort(containerPort: 4443, name: "https", protocol: "TCP")
        ]
        let secCtx = core.v1.SecurityContext(
            allowPrivilegeEscalation: false,
            readOnlyRootFilesystem: true,
            runAsNonRoot: true
        )
        let mounts: [core.v1.VolumeMount] = [
            core.v1.VolumeMount(mountPath: "/tmp", name: "tmp-dir")
        ]
        let container = core.v1.Container(
            args: containerArgs,
            image: imageRef,
            livenessProbe: livenessProbe,
            name: Self.name,
            ports: containerPorts,
            readinessProbe: readinessProbe,
            securityContext: secCtx,
            volumeMounts: mounts
        )
        let nodeSelector: [String: String] = ["kubernetes.io/os": "linux"]
        let volumes: [core.v1.Volume] = [
            core.v1.Volume(emptyDir: core.v1.EmptyDirVolumeSource(), name: "tmp-dir")
        ]
        let podSpec = core.v1.PodSpec(
            containers: [container],
            nodeSelector: nodeSelector,
            priorityClassName: "system-cluster-critical",
            serviceAccountName: Self.name,
            volumes: volumes
        )
        let podTemplate = core.v1.PodTemplateSpec(
            metadata: meta.v1.ObjectMeta(labels: labels),
            spec: podSpec
        )
        let deploySpec = apps.v1.DeploymentSpec(
            selector: meta.v1.LabelSelector(matchLabels: labels),
            template: podTemplate
        )
        return apps.v1.Deployment(
            metadata: meta.v1.ObjectMeta(
                labels: labels,
                name: Self.name,
                namespace: Self.namespace
            ),
            spec: deploySpec
        )
    }

    private func applyAPIService() async throws {
        let apiServiceName = "v1beta1.metrics.k8s.io"
        let apiSvc = apiregistration.v1.APIService(
            metadata: meta.v1.ObjectMeta(
                labels: ["k8s-app": Self.name],
                name: apiServiceName
            ),
            spec: apiregistration.v1.APIServiceSpec(
                group: "metrics.k8s.io",
                groupPriorityMinimum: 100,
                insecureSkipTLSVerify: true,
                service: apiregistration.v1.ServiceReference(
                    name: Self.name,
                    namespace: Self.namespace,
                    port: 443
                ),
                version: "v1beta1",
                versionPriority: 100
            )
        )
        do {
            _ = try await client.apiRegistrationV1.apiServices.get(name: apiServiceName)
            logger.debug("MetricsServerApplier: APIService already exists")
        } catch let clientError as SwiftkubeClientError {
            guard case .statusError(let statusError) = clientError, statusError.code == 404 else { throw clientError }
            try await createOrIgnoreConflict("APIService") {
                _ = try await self.client.apiRegistrationV1.apiServices.create(apiSvc)
            }
        }
    }

    // MARK: - Private helpers

    /// Runs `body`; treats 409 Conflict as "already exists" (race between two kanata processes).
    private func createOrIgnoreConflict(_ objectKind: String, body: () async throws -> Void) async throws {
        do {
            try await body()
            logger.info("MetricsServerApplier: created \(objectKind)")
        } catch let clientError as SwiftkubeClientError {
            if case .statusError(let statusError) = clientError, statusError.code == 409 {
                logger.debug("MetricsServerApplier: \(objectKind) 409 conflict — already exists")
                return
            }
            throw clientError
        }
    }

    /// Returns true for errors that indicate the apiserver is not yet reachable.
    private func isConnectivityError(_ error: Error) -> Bool {
        if let clientError = error as? SwiftkubeClientError {
            if case .statusError(let statusError) = clientError {
                let code = statusError.code ?? 0
                return code >= 500
            }
            return true
        }
        return true
    }
}
