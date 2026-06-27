// NamedPortResolverTests.swift — swift-testing unit tests for NamedPortResolver
//
// Covers numeric resolution, named-port match against container.ports, and the
// caller-side fallbacks exercised end-to-end through ProbeSpec.from / LifecycleHook.from.

import Foundation
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - NamedPortResolver (direct)

@Suite("NamedPortResolver")
struct NamedPortResolverTests {

    private func ports(_ pairs: [(String?, Int32)]) -> [core.v1.ContainerPort] {
        pairs.map { core.v1.ContainerPort(containerPort: $0.1, name: $0.0) }
    }

    @Test("numeric IntOrString resolves to that integer")
    func numericResolves() {
        let port: IntOrString = 80
        #expect(NamedPortResolver.resolve(port, containerPorts: nil) == 80)
        // A numeric port ignores any named container ports.
        #expect(NamedPortResolver.resolve(port, containerPorts: ports([("http", 8080)])) == 80)
    }

    @Test("named port matches a containerPort by name")
    func namedResolves() {
        let port: IntOrString = "http"
        let cps = ports([("metrics", 9090), ("http", 8080)])
        #expect(NamedPortResolver.resolve(port, containerPorts: cps) == 8080)
    }

    @Test("named port with no matching name returns nil")
    func namedNoMatchReturnsNil() {
        let port: IntOrString = "http"
        #expect(NamedPortResolver.resolve(port, containerPorts: ports([("metrics", 9090)])) == nil)
        #expect(NamedPortResolver.resolve(port, containerPorts: nil) == nil)
        #expect(NamedPortResolver.resolve(port, containerPorts: []) == nil)
    }
}

// MARK: - ProbeSpec.from (named-port end-to-end)

@Suite("ProbeSpec.from named-port resolution")
struct ProbeSpecNamedPortTests {

    private func ports(_ pairs: [(String?, Int32)]) -> [core.v1.ContainerPort] {
        pairs.map { core.v1.ContainerPort(containerPort: $0.1, name: $0.0) }
    }

    @Test("httpGet numeric port passes through")
    func httpNumeric() {
        let probe = core.v1.Probe(httpGet: core.v1.HTTPGetAction(port: 80))
        let spec = ProbeSpec.from(probe, podIP: "10.0.0.1", containerPorts: ports([("http", 8080)]))
        guard case .httpGet(_, let port, _, _, _) = spec else {
            Issue.record("Expected .httpGet, got \(String(describing: spec))")
            return
        }
        #expect(port == 80)
    }

    @Test("httpGet named port resolves to containerPort")
    func httpNamed() {
        let probe = core.v1.Probe(httpGet: core.v1.HTTPGetAction(port: "http"))
        let spec = ProbeSpec.from(probe, podIP: "10.0.0.1", containerPorts: ports([("http", 8080)]))
        guard case .httpGet(_, let port, _, _, _) = spec else {
            Issue.record("Expected .httpGet, got \(String(describing: spec))")
            return
        }
        #expect(port == 8080)
    }

    @Test("tcpSocket named port resolves to containerPort")
    func tcpNamed() {
        let probe = core.v1.Probe(tcpSocket: core.v1.TCPSocketAction(port: "metrics"))
        let spec = ProbeSpec.from(probe, podIP: "10.0.0.1", containerPorts: ports([("metrics", 9090)]))
        guard case .tcpSocket(_, let port) = spec else {
            Issue.record("Expected .tcpSocket, got \(String(describing: spec))")
            return
        }
        #expect(port == 9090)
    }

    @Test("unresolved named port falls back to first containerPort")
    func unresolvedFallsBackToFirst() {
        let probe = core.v1.Probe(httpGet: core.v1.HTTPGetAction(port: "nope"))
        let spec = ProbeSpec.from(probe, podIP: "10.0.0.1", containerPorts: ports([("metrics", 9090)]))
        guard case .httpGet(_, let port, _, _, _) = spec else {
            Issue.record("Expected .httpGet, got \(String(describing: spec))")
            return
        }
        #expect(port == 9090)
    }

    @Test("unresolved named port with no containerPorts falls back to 80")
    func unresolvedFallsBackTo80() {
        let probe = core.v1.Probe(httpGet: core.v1.HTTPGetAction(port: "nope"))
        let spec = ProbeSpec.from(probe, podIP: "10.0.0.1", containerPorts: nil)
        guard case .httpGet(_, let port, _, _, _) = spec else {
            Issue.record("Expected .httpGet, got \(String(describing: spec))")
            return
        }
        #expect(port == 80)
    }
}

// MARK: - LifecycleHook.from (named-port end-to-end)

@Suite("LifecycleHook.from named-port resolution")
struct LifecycleHookNamedPortTests {

    private func ports(_ pairs: [(String?, Int32)]) -> [core.v1.ContainerPort] {
        pairs.map { core.v1.ContainerPort(containerPort: $0.1, name: $0.0) }
    }

    @Test("httpGet named port resolves to containerPort")
    func httpNamed() {
        let handler = core.v1.LifecycleHandler(httpGet: core.v1.HTTPGetAction(port: "http"))
        let hook = LifecycleHook.from(handler, podIP: "10.0.0.1", containerPorts: ports([("http", 8080)]))
        guard case .httpGet(_, let port, _, _, _) = hook else {
            Issue.record("Expected .httpGet, got \(String(describing: hook))")
            return
        }
        #expect(port == 8080)
    }

    @Test("tcpSocket unresolved named port falls back to first containerPort")
    func tcpUnresolvedFallsBackToFirst() {
        let handler = core.v1.LifecycleHandler(tcpSocket: core.v1.TCPSocketAction(port: "nope"))
        let hook = LifecycleHook.from(handler, podIP: "10.0.0.1", containerPorts: ports([("metrics", 9090)]))
        guard case .tcpSocket(_, let port) = hook else {
            Issue.record("Expected .tcpSocket, got \(String(describing: hook))")
            return
        }
        #expect(port == 9090)
    }

    @Test("unresolved named port with no containerPorts falls back to 80")
    func unresolvedFallsBackTo80() {
        let handler = core.v1.LifecycleHandler(httpGet: core.v1.HTTPGetAction(port: "nope"))
        let hook = LifecycleHook.from(handler, podIP: "10.0.0.1", containerPorts: nil)
        guard case .httpGet(_, let port, _, _, _) = hook else {
            Issue.record("Expected .httpGet, got \(String(describing: hook))")
            return
        }
        #expect(port == 80)
    }
}
