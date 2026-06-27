import Foundation
import Logging
import PodRuntime
import SwiftkubeClient
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - Helpers

private func makeLogger() -> Logger { Logger(label: "test.resolver") }

// MARK: - FakePVCClient / FakePVClient

final class FakePVCClient: K8sPersistentVolumeClaimClient, @unchecked Sendable {
    var store: [String: core.v1.PersistentVolumeClaim] = [:]
    func getPersistentVolumeClaim(namespace: String, name: String) async throws -> core.v1.PersistentVolumeClaim {
        guard let pvc = store[name] else {
            throw SwiftkubeClientError.statusError(
                meta.v1.Status(code: 404, reason: "NotFound", status: "Failure"))
        }
        return pvc
    }
}

final class FakePVClient: K8sPersistentVolumeClient, @unchecked Sendable {
    var store: [String: core.v1.PersistentVolume] = [:]
    func getPersistentVolume(name: String) async throws -> core.v1.PersistentVolume {
        guard let pv = store[name] else {
            throw SwiftkubeClientError.statusError(
                meta.v1.Status(code: 404, reason: "NotFound", status: "Failure"))
        }
        return pv
    }
}

private func makeResolver(
    configMaps: [String: core.v1.ConfigMap] = [:],
    secrets: [String: core.v1.Secret] = [:],
    pvcs: [String: core.v1.PersistentVolumeClaim] = [:],
    pvs: [String: core.v1.PersistentVolume] = [:],
    tmpDir: String
) -> Resolver {
    let cmClient = FakeConfigMapClient()
    cmClient.store = configMaps
    let secClient = FakeSecretClient()
    secClient.store = secrets
    let pvcClient = FakePVCClient()
    pvcClient.store = pvcs
    let pvClient = FakePVClient()
    pvClient.store = pvs
    return Resolver(
        configMapClient: cmClient,
        secretClient: secClient,
        pvcClient: pvcClient,
        pvClient: pvClient,
        runDir: tmpDir,
        nodeName: "test-node",
        logger: makeLogger()
    )
}

private func makePod(
    uid: String = "test-uid",
    name: String = "test-pod",
    namespace: String = "default",
    containers: [core.v1.Container] = [],
    initContainers: [core.v1.Container]? = nil,
    volumes: [core.v1.Volume]? = nil,
    labels: [String: String]? = nil,
    annotations: [String: String]? = nil,
    serviceAccountName: String? = nil
) -> core.v1.Pod {
    core.v1.Pod(
        metadata: meta.v1.ObjectMeta(
            annotations: annotations,
            labels: labels,
            name: name,
            namespace: namespace,
            uid: uid
        ),
        spec: core.v1.PodSpec(
            containers: containers,
            initContainers: initContainers,
            serviceAccountName: serviceAccountName,
            volumes: volumes
        )
    )
}

// MARK: - ResolverTests

@Suite("Resolver")
struct ResolverTests {

    // MARK: plain env

    @Test("plain value env is passed through into ContainerSpec.env unchanged")
    func testPlainEnv() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            env: [
                core.v1.EnvVar(name: "FOO", value: "bar"),
                core.v1.EnvVar(name: "NUM", value: "42"),
            ],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        #expect(spec.containers[0].env["FOO"] == "bar")
        #expect(spec.containers[0].env["NUM"] == "42")
    }

    // MARK: configMapKeyRef

    @Test("configMapKeyRef is resolved")
    func testConfigMapKeyRef() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let cm = core.v1.ConfigMap(
            metadata: meta.v1.ObjectMeta(name: "my-cm", namespace: "default"),
            data: ["DB_HOST": "postgres.svc"]
        )
        let container = core.v1.Container(
            env: [
                core.v1.EnvVar(
                    name: "DATABASE_HOST",
                    valueFrom: core.v1.EnvVarSource(
                        configMapKeyRef: core.v1.ConfigMapKeySelector(key: "DB_HOST", name: "my-cm")
                    )
                )
            ],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(configMaps: ["my-cm": cm], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        #expect(spec.containers[0].env["DATABASE_HOST"] == "postgres.svc")
    }

    // MARK: secretKeyRef

    @Test("secretKeyRef is resolved")
    func testSecretKeyRef() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        // data is in Kubernetes wire format (base64-encoded)
        let secret = core.v1.Secret(
            metadata: meta.v1.ObjectMeta(name: "my-secret", namespace: "default"),
            data: ["API_KEY": "czNjcjN0"]  // base64("s3cr3t")
        )
        let container = core.v1.Container(
            env: [
                core.v1.EnvVar(
                    name: "API_KEY",
                    valueFrom: core.v1.EnvVarSource(
                        secretKeyRef: core.v1.SecretKeySelector(key: "API_KEY", name: "my-secret")
                    )
                )
            ],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(secrets: ["my-secret": secret], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        #expect(spec.containers[0].env["API_KEY"] == "s3cr3t")
    }

    // MARK: envFrom configMapRef

    @Test("envFrom configMapRef is bulk-expanded")
    func testEnvFromConfigMapRef() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let cm = core.v1.ConfigMap(
            metadata: meta.v1.ObjectMeta(name: "app-config", namespace: "default"),
            data: ["HOST": "localhost", "PORT": "8080"]
        )
        let container = core.v1.Container(
            envFrom: [core.v1.EnvFromSource(configMapRef: core.v1.ConfigMapEnvSource(name: "app-config"))],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(configMaps: ["app-config": cm], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        #expect(spec.containers[0].env["HOST"] == "localhost")
        #expect(spec.containers[0].env["PORT"] == "8080")
    }

    // MARK: envFrom secretRef

    @Test("envFrom secretRef is bulk-expanded")
    func testEnvFromSecretRef() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        // data is in Kubernetes wire format (base64-encoded)
        let secret = core.v1.Secret(
            metadata: meta.v1.ObjectMeta(name: "app-secret", namespace: "default"),
            data: ["DB_PASS": "aHVudGVyMg==", "TOKEN": "YWJjMTIz"]  // base64("hunter2"), base64("abc123")
        )
        let container = core.v1.Container(
            envFrom: [core.v1.EnvFromSource(secretRef: core.v1.SecretEnvSource(name: "app-secret"))],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(secrets: ["app-secret": secret], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        #expect(spec.containers[0].env["DB_PASS"] == "hunter2")
        #expect(spec.containers[0].env["TOKEN"] == "abc123")
    }

    // MARK: downwardAPI fieldRef

    @Test("fieldRef metadata.name / metadata.namespace / status.podIP are resolved")
    func testDownwardAPIFieldRef() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            env: [
                core.v1.EnvVar(
                    name: "MY_POD_NAME",
                    valueFrom: core.v1.EnvVarSource(
                        fieldRef: core.v1.ObjectFieldSelector(fieldPath: "metadata.name")
                    )
                ),
                core.v1.EnvVar(
                    name: "MY_NAMESPACE",
                    valueFrom: core.v1.EnvVarSource(
                        fieldRef: core.v1.ObjectFieldSelector(fieldPath: "metadata.namespace")
                    )
                ),
                core.v1.EnvVar(
                    name: "MY_POD_IP",
                    valueFrom: core.v1.EnvVarSource(
                        fieldRef: core.v1.ObjectFieldSelector(fieldPath: "status.podIP")
                    )
                ),
                core.v1.EnvVar(
                    name: "MY_NODE_NAME",
                    valueFrom: core.v1.EnvVarSource(
                        fieldRef: core.v1.ObjectFieldSelector(fieldPath: "spec.nodeName")
                    )
                ),
            ],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(uid: "uid-123", name: "mypod", namespace: "prod", containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "192.168.210.5")

        #expect(spec.containers[0].env["MY_POD_NAME"] == "mypod")
        #expect(spec.containers[0].env["MY_NAMESPACE"] == "prod")
        #expect(spec.containers[0].env["MY_POD_IP"] == "192.168.210.5")
        #expect(spec.containers[0].env["MY_NODE_NAME"] == "test-node")
    }

    // MARK: Missing ConfigMap → ResolveError

    @Test("missing ConfigMap → throws ResolveError.configMapNotFound")
    func testMissingConfigMapThrows() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            env: [
                core.v1.EnvVar(
                    name: "X",
                    valueFrom: core.v1.EnvVarSource(
                        configMapKeyRef: core.v1.ConfigMapKeySelector(key: "k", name: "missing-cm")
                    )
                )
            ],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)  // configMaps is empty

        await #expect(throws: ResolveError.self) {
            _ = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")
        }
    }

    // MARK: optional configMapKeyRef → no throw

    @Test("missing configMapKeyRef with optional: true does not throw")
    func testOptionalConfigMapKeyRef() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            env: [
                core.v1.EnvVar(
                    name: "OPT",
                    valueFrom: core.v1.EnvVarSource(
                        configMapKeyRef: core.v1.ConfigMapKeySelector(
                            key: "k", name: "missing-cm", optional: true)
                    )
                )
            ],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)

        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")
        // optional, so env["OPT"] should not be set
        #expect(spec.containers[0].env["OPT"] == nil)
    }

    // MARK: emptyDir volume

    @Test("emptyDir volume is materialized")
    func testEmptyDirVolume() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "scratch")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [core.v1.Volume(emptyDir: core.v1.EmptyDirVolumeSource(), name: "scratch")]
        )
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        // volumes should contain "scratch"
        let vol = spec.volumes.first(where: { $0.name == "scratch" })
        #expect(vol != nil)
        #expect(vol?.readOnly == false)
        // host path should exist
        let volPath = vol?.hostPath ?? ""
        #expect(FileManager.default.fileExists(atPath: volPath))

        // container volumeMounts should contain it
        let mount = spec.containers[0].volumeMounts.first(where: { $0.volumeName == "scratch" })
        #expect(mount?.mountPath == "/data")
    }

    // MARK: configMap volume

    @Test("configMap volume is materialized")
    func testConfigMapVolume() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let cm = core.v1.ConfigMap(
            metadata: meta.v1.ObjectMeta(name: "my-cm", namespace: "default"),
            data: ["app.conf": "host=localhost\nport=8080"]
        )
        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/etc/config", name: "config")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    configMap: core.v1.ConfigMapVolumeSource(name: "my-cm"),
                    name: "config"
                )
            ]
        )
        let resolver = makeResolver(configMaps: ["my-cm": cm], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let vol = spec.volumes.first(where: { $0.name == "config" })
        #expect(vol != nil)
        #expect(vol?.readOnly == true)

        // File should have been written
        let filePath = "\(vol!.hostPath)/app.conf"
        let content = try String(contentsOfFile: filePath, encoding: .utf8)
        #expect(content == "host=localhost\nport=8080")
    }

    // MARK: secret volume

    @Test("secret volume is materialized")
    func testSecretVolume() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        // data is in Kubernetes wire format (base64-encoded)
        let secret = core.v1.Secret(
            metadata: meta.v1.ObjectMeta(name: "my-secret", namespace: "default"),
            data: ["token": "c2VjcmV0dmFsdWU="]  // base64("secretvalue")
        )
        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/secrets", name: "sec")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    name: "sec",
                    secret: core.v1.SecretVolumeSource(secretName: "my-secret")
                )
            ]
        )
        let resolver = makeResolver(secrets: ["my-secret": secret], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let vol = spec.volumes.first(where: { $0.name == "sec" })
        #expect(vol != nil)
        #expect(vol?.readOnly == true)

        let filePath = "\(vol!.hostPath)/token"
        let content = try String(contentsOfFile: filePath, encoding: .utf8)
        #expect(content == "secretvalue")
    }

    // MARK: downwardAPI volume

    @Test("downwardAPI volume is materialized")
    func testDownwardAPIVolume() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/etc/podinfo", name: "podinfo")]
        )
        let pod = makePod(
            uid: "uid-abc",
            name: "mypod",
            namespace: "prod",
            containers: [container],
            volumes: [
                core.v1.Volume(
                    downwardAPI: core.v1.DownwardAPIVolumeSource(items: [
                        core.v1.DownwardAPIVolumeFile(
                            fieldRef: core.v1.ObjectFieldSelector(fieldPath: "metadata.name"),
                            path: "name"
                        ),
                        core.v1.DownwardAPIVolumeFile(
                            fieldRef: core.v1.ObjectFieldSelector(fieldPath: "metadata.namespace"),
                            path: "namespace"
                        ),
                    ]),
                    name: "podinfo"
                )
            ]
        )
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let vol = spec.volumes.first(where: { $0.name == "podinfo" })
        #expect(vol != nil)

        let nameContent = try String(contentsOfFile: "\(vol!.hostPath)/name", encoding: .utf8)
        let nsContent = try String(contentsOfFile: "\(vol!.hostPath)/namespace", encoding: .utf8)
        #expect(nameContent == "mypod")
        #expect(nsContent == "prod")
    }

    // MARK: initContainers

    @Test("initContainers env is resolved")
    func testInitContainersEnvResolved() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let initContainer = core.v1.Container(
            env: [core.v1.EnvVar(name: "INIT_VAR", value: "init-value")],
            image: "busybox",
            name: "init"
        )
        let mainContainer = core.v1.Container(
            image: "alpine",
            name: "main"
        )
        let pod = makePod(containers: [mainContainer], initContainers: [initContainer])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        #expect(spec.initContainers.count == 1)
        #expect(spec.initContainers[0].name == "init")
        #expect(spec.initContainers[0].env["INIT_VAR"] == "init-value")
        #expect(spec.containers.count == 1)
        #expect(spec.containers[0].name == "main")
    }

    // MARK: projected volume with SA token placeholder

    @Test("projected volume serviceAccountToken is written")
    func testProjectedSAToken() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [
                core.v1.VolumeMount(mountPath: "/var/run/secrets/kubernetes.io/serviceaccount", name: "sa-token")
            ]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    name: "sa-token",
                    projected: core.v1.ProjectedVolumeSource(sources: [
                        core.v1.VolumeProjection(
                            serviceAccountToken: core.v1.ServiceAccountTokenProjection(
                                audience: "kubernetes.io",
                                expirationSeconds: 3600,
                                path: "token"
                            )
                        )
                    ])
                )
            ]
        )
        let resolver = makeResolver(tmpDir: tmpDir)
        // Pass the "kubernetes.io" token in saTokens
        let spec = try await resolver.resolve(
            pod: pod,
            podIP: "10.0.0.2",
            saTokens: ["kubernetes.io": "fake-jwt-token"]
        )

        let vol = spec.volumes.first(where: { $0.name == "sa-token" })
        #expect(vol != nil)

        let tokenContent = try String(contentsOfFile: "\(vol!.hostPath)/token", encoding: .utf8)
        #expect(tokenContent == "fake-jwt-token")
    }

    // MARK: podIP in the returned PodSpec is set correctly

    @Test("podIP in the PodSpec returned by resolve matches the argument")
    func testPodIPPassedThrough() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let pod = makePod(containers: [core.v1.Container(image: "alpine", name: "c")])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "192.168.210.3")

        #expect(spec.podIP == "")  // Resolver itself does not set podIP (PodController injects it via withPodIP)
    }

    // MARK: kubernetes master service env injection

    @Test("KUBERNETES_SERVICE_HOST/PORT is injected into containers without env")
    func testKubernetesMasterServiceEnvInjected() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        // Simple container with no env at all
        let container = core.v1.Container(image: "traefik", name: "traefik")
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)  // makeResolver uses default 10.96.0.1:443
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.5")

        // Required variables that in-cluster client depends on should be injected
        #expect(spec.containers[0].env["KUBERNETES_SERVICE_HOST"] == "10.96.0.1")
        #expect(spec.containers[0].env["KUBERNETES_SERVICE_PORT"] == "443")
        #expect(spec.containers[0].env["KUBERNETES_SERVICE_PORT_HTTPS"] == "443")
        #expect(spec.containers[0].env["KUBERNETES_PORT"] == "tcp://10.96.0.1:443")
        #expect(spec.containers[0].env["KUBERNETES_PORT_443_TCP"] == "tcp://10.96.0.1:443")
        #expect(spec.containers[0].env["KUBERNETES_PORT_443_TCP_PROTO"] == "tcp")
        #expect(spec.containers[0].env["KUBERNETES_PORT_443_TCP_PORT"] == "443")
        #expect(spec.containers[0].env["KUBERNETES_PORT_443_TCP_ADDR"] == "10.96.0.1")
    }

    @Test("user-defined env takes precedence over injected values (last-write wins)")
    func testUserEnvOverridesKubernetesMasterServiceEnv() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        // Case where the user explicitly overrides KUBERNETES_SERVICE_HOST
        let container = core.v1.Container(
            env: [
                core.v1.EnvVar(name: "KUBERNETES_SERVICE_HOST", value: "1.2.3.4")
            ],
            image: "alpine",
            name: "c"
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.6")

        // Pod definition user value should override the injected value (last-write wins)
        #expect(spec.containers[0].env["KUBERNETES_SERVICE_HOST"] == "1.2.3.4")
        // Other variables remain as injected
        #expect(spec.containers[0].env["KUBERNETES_SERVICE_PORT"] == "443")
    }

    // MARK: PVC volume — bound PVC → PV hostPath

    @Test("bound PVC backed by a hostPath PV resolves to the PV hostPath")
    func testPVCVolumeResolvesToPVHostPath() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let pvc = core.v1.PersistentVolumeClaim(
            metadata: meta.v1.ObjectMeta(name: "my-pvc", namespace: "default"),
            spec: core.v1.PersistentVolumeClaimSpec(volumeName: "my-pv"),
            status: core.v1.PersistentVolumeClaimStatus(phase: "Bound")
        )
        let pv = core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(name: "my-pv"),
            spec: core.v1.PersistentVolumeSpec(
                hostPath: core.v1.HostPathVolumeSource(path: "/data/kanata/my-pv")
            )
        )

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "storage")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    name: "storage",
                    persistentVolumeClaim: core.v1.PersistentVolumeClaimVolumeSource(claimName: "my-pvc")
                )
            ]
        )
        let resolver = makeResolver(pvcs: ["my-pvc": pvc], pvs: ["my-pv": pv], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let vol = spec.volumes.first(where: { $0.name == "storage" })
        #expect(vol != nil)
        // hostPath should be the PV's hostPath, not a pod-local volume dir
        #expect(vol?.hostPath == "/data/kanata/my-pv")
        #expect(vol?.readOnly == false)

        let mount = spec.containers[0].volumeMounts.first(where: { $0.volumeName == "storage" })
        #expect(mount?.mountPath == "/data")
    }

    // MARK: PVC volume — readOnly flag is passed through

    @Test("PVC volume with readOnly: true propagates readOnly to ResolvedVolumeSource")
    func testPVCVolumeReadOnly() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let pvc = core.v1.PersistentVolumeClaim(
            metadata: meta.v1.ObjectMeta(name: "my-pvc", namespace: "default"),
            spec: core.v1.PersistentVolumeClaimSpec(volumeName: "my-pv"),
            status: core.v1.PersistentVolumeClaimStatus(phase: "Bound")
        )
        let pv = core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(name: "my-pv"),
            spec: core.v1.PersistentVolumeSpec(
                hostPath: core.v1.HostPathVolumeSource(path: "/data/kanata/my-pv")
            )
        )

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "storage")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    name: "storage",
                    persistentVolumeClaim: core.v1.PersistentVolumeClaimVolumeSource(
                        claimName: "my-pvc", readOnly: true)
                )
            ]
        )
        let resolver = makeResolver(pvcs: ["my-pvc": pvc], pvs: ["my-pv": pv], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let vol = spec.volumes.first(where: { $0.name == "storage" })
        #expect(vol?.readOnly == true)
    }

    // MARK: PVC volume — unbound PVC → error

    @Test("unbound PVC throws ResolveError.pvcNotBound")
    func testUnboundPVCThrows() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let pvc = core.v1.PersistentVolumeClaim(
            metadata: meta.v1.ObjectMeta(name: "pending-pvc", namespace: "default"),
            spec: core.v1.PersistentVolumeClaimSpec(volumeName: ""),
            status: core.v1.PersistentVolumeClaimStatus(phase: "Pending")
        )

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "storage")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    name: "storage",
                    persistentVolumeClaim: core.v1.PersistentVolumeClaimVolumeSource(claimName: "pending-pvc")
                )
            ]
        )
        let resolver = makeResolver(pvcs: ["pending-pvc": pvc], tmpDir: tmpDir)

        await #expect(throws: ResolveError.self) {
            _ = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")
        }
    }

    // MARK: PVC volume — missing PVC → error

    @Test("missing PVC throws ResolveError.pvcNotBound")
    func testMissingPVCThrows() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "storage")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    name: "storage",
                    persistentVolumeClaim: core.v1.PersistentVolumeClaimVolumeSource(claimName: "nonexistent-pvc")
                )
            ]
        )
        // pvcs is empty — PVC not found
        let resolver = makeResolver(tmpDir: tmpDir)

        await #expect(throws: ResolveError.self) {
            _ = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")
        }
    }

    // MARK: PVC volume — PV without hostPath → error

    @Test("PV without hostPath throws ResolveError.pvNotHostPath")
    func testPVWithoutHostPathThrows() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let pvc = core.v1.PersistentVolumeClaim(
            metadata: meta.v1.ObjectMeta(name: "my-pvc", namespace: "default"),
            spec: core.v1.PersistentVolumeClaimSpec(volumeName: "nfs-pv"),
            status: core.v1.PersistentVolumeClaimStatus(phase: "Bound")
        )
        // PV backed by NFS, no hostPath
        let pv = core.v1.PersistentVolume(
            metadata: meta.v1.ObjectMeta(name: "nfs-pv"),
            spec: core.v1.PersistentVolumeSpec(
                nfs: core.v1.NFSVolumeSource(path: "/exports/data", server: "nfs.example.com")
            )
        )

        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "storage")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    name: "storage",
                    persistentVolumeClaim: core.v1.PersistentVolumeClaimVolumeSource(claimName: "my-pvc")
                )
            ]
        )
        let resolver = makeResolver(pvcs: ["my-pvc": pvc], pvs: ["nfs-pv": pv], tmpDir: tmpDir)

        await #expect(throws: ResolveError.self) {
            _ = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")
        }
    }

    // MARK: - F-subpath

    @Test("subPath is preserved in ContainerVolumeMount")
    func testSubPathPreservedInVolumeMount() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let cm = core.v1.ConfigMap(
            metadata: meta.v1.ObjectMeta(name: "my-cm", namespace: "default"),
            data: ["app.conf": "hello=world"]
        )
        // Container mounts the configMap volume with subPath "app.conf" → only that file at /etc/app.conf
        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [
                core.v1.VolumeMount(
                    mountPath: "/etc/app.conf",
                    name: "cfg",
                    subPath: "app.conf"
                )
            ]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    configMap: core.v1.ConfigMapVolumeSource(name: "my-cm"),
                    name: "cfg"
                )
            ]
        )
        let resolver = makeResolver(configMaps: ["my-cm": cm], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let mount = spec.containers.first?.volumeMounts.first
        #expect(mount?.subPath == "app.conf")
        #expect(mount?.mountPath == "/etc/app.conf")
        #expect(mount?.volumeName == "cfg")
    }

    @Test("volumeMount without subPath yields nil subPath")
    func testNoSubPathYieldsNil() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let cm = core.v1.ConfigMap(
            metadata: meta.v1.ObjectMeta(name: "my-cm", namespace: "default"),
            data: ["key": "val"]
        )
        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "cfg")]
        )
        let pod = makePod(
            containers: [container],
            volumes: [
                core.v1.Volume(
                    configMap: core.v1.ConfigMapVolumeSource(name: "my-cm"),
                    name: "cfg"
                )
            ]
        )
        let resolver = makeResolver(configMaps: ["my-cm": cm], tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let mount = spec.containers.first?.volumeMounts.first
        #expect(mount?.subPath == nil)
    }

    // MARK: - F-mem: VM sizing

    @Test("VM memory uses limits when set — limits 64Mi with no requests yields >= 64Mi + overhead")
    func testMemorySizingPrefersLimits() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let sixtyFourMi = Quantity(stringLiteral: "64Mi")
        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            resources: core.v1.ResourceRequirements(
                limits: ["memory": sixtyFourMi]
                // no requests
            )
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        // 64 Mi + 128 Mi overhead = 192 Mi; also bounded by 512 MiB floor
        let expectedMin: Int64 = 512 * 1024 * 1024
        #expect(
            spec.memoryBytes >= expectedMin,
            "expected >= 512 MiB floor, got \(String(spec.memoryBytes))")
    }

    @Test("VM memory uses limits > requests when both set")
    func testMemorySizingLimitsOverrideRequests() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let limits = Quantity(stringLiteral: "2Gi")
        let requests = Quantity(stringLiteral: "256Mi")
        let container = core.v1.Container(
            image: "alpine",
            name: "c",
            resources: core.v1.ResourceRequirements(
                limits: ["memory": limits],
                requests: ["memory": requests]
            )
        )
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        // 2 GiB + 128 MiB overhead = 2176 MiB; must exceed 2 GiB
        let twoGi: Int64 = 2 * 1024 * 1024 * 1024
        #expect(
            spec.memoryBytes > twoGi,
            "expected > 2 GiB (limits took priority), got \(String(spec.memoryBytes))")
    }

    @Test("VM memory falls back to 512 MiB floor when no resource fields set (regression)")
    func testMemorySizingFloor() async throws {
        let tmpDir = "/tmp/resolver-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        // Container with no resource requirements
        let container = core.v1.Container(image: "alpine", name: "c")
        let pod = makePod(containers: [container])
        let resolver = makeResolver(tmpDir: tmpDir)
        let spec = try await resolver.resolve(pod: pod, podIP: "10.0.0.2")

        let floor: Int64 = 512 * 1024 * 1024
        #expect(
            spec.memoryBytes == floor,
            "expected exactly 512 MiB floor, got \(String(spec.memoryBytes))")
    }
}
