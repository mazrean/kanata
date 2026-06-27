import Foundation
import Testing

@testable import KanataCore

@Suite("normalizeImageReference")
struct ImageRefUtilsTests {

    @Test("fully-qualified with tag is unchanged")
    func fullyQualifiedWithTag() {
        #expect(normalizeImageReference("docker.io/nicolaka/netshoot:latest") == "docker.io/nicolaka/netshoot:latest")
        #expect(normalizeImageReference("docker.io/coredns/coredns:1.12.1") == "docker.io/coredns/coredns:1.12.1")
        #expect(normalizeImageReference("ghcr.io/foo/bar:v1") == "ghcr.io/foo/bar:v1")
    }

    @Test("short name gets docker.io/library prefix")
    func shortName() {
        #expect(normalizeImageReference("alpine:3.21") == "docker.io/library/alpine:3.21")
        #expect(normalizeImageReference("nginx:1.27-alpine") == "docker.io/library/nginx:1.27-alpine")
    }

    @Test("user/image gets docker.io prefix")
    func userImage() {
        #expect(normalizeImageReference("myuser/myapp:latest") == "docker.io/myuser/myapp:latest")
    }

    @Test("short name without tag gets :latest appended")
    func shortNameNoTag() {
        #expect(normalizeImageReference("alpine") == "docker.io/library/alpine:latest")
    }

    @Test("host:port registry is preserved")
    func hostPort() {
        #expect(normalizeImageReference("localhost:5000/foo:latest") == "localhost:5000/foo:latest")
    }

    @Test("digest reference is preserved")
    func digestRef() {
        let sha = "sha256:abc123"
        let input = "docker.io/library/nginx@\(sha)"
        #expect(normalizeImageReference(input) == input)
    }
}
