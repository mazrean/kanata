import ContainerizationError
// Tests for the isImagePullFailure(_:) predicate in PodShimService.
// Verifies that HTTP 4xx from a registry and ContainerizationError(.notFound)
// are recognised as image-pull failures, while other errors are not.
import ContainerizationOCI
import NIOHTTP1
import Testing

@testable import PodHost

@Suite("isImagePullFailure")
struct ImagePullErrorTests {
    // MARK: RegistryClient.Error cases

    @available(macOS 26.0, *)
    @Test("HTTP 404 Not Found → true")
    func http404IsImagePullFailure() {
        let err = RegistryClient.Error.invalidStatus(
            url: "https://ghcr.io/v2/foo/bar/manifests/latest",
            .notFound,
            reason: "MANIFEST_UNKNOWN"
        )
        #expect(isImagePullFailure(err))
    }

    @available(macOS 26.0, *)
    @Test("HTTP 401 Unauthorized → true")
    func http401IsImagePullFailure() {
        let err = RegistryClient.Error.invalidStatus(
            url: "https://registry-1.docker.io/v2/library/alpine/manifests/3.21",
            .unauthorized
        )
        #expect(isImagePullFailure(err))
    }

    @available(macOS 26.0, *)
    @Test("HTTP 403 Forbidden → true")
    func http403IsImagePullFailure() {
        let err = RegistryClient.Error.invalidStatus(
            url: "https://ghcr.io/v2/private/repo/manifests/latest",
            .forbidden
        )
        #expect(isImagePullFailure(err))
    }

    @available(macOS 26.0, *)
    @Test("HTTP 500 Internal Server Error → false (server-side fault, not pull failure)")
    func http500IsNotImagePullFailure() {
        let err = RegistryClient.Error.invalidStatus(
            url: "https://ghcr.io/v2/foo/manifests/latest",
            .internalServerError
        )
        #expect(!isImagePullFailure(err))
    }

    // MARK: ContainerizationError cases

    @available(macOS 26.0, *)
    @Test("ContainerizationError(.notFound) → true")
    func containerizationNotFoundIsImagePullFailure() {
        let err = ContainerizationError(.notFound, message: "content at path /some/blob")
        #expect(isImagePullFailure(err))
    }

    @available(macOS 26.0, *)
    @Test("ContainerizationError(.internalError) → false")
    func containerizationInternalErrorIsNotImagePullFailure() {
        let err = ContainerizationError(.internalError, message: "disk full")
        #expect(!isImagePullFailure(err))
    }

    // MARK: Unrelated errors

    @available(macOS 26.0, *)
    @Test("Arbitrary Swift error → false")
    func arbitraryErrorIsNotImagePullFailure() {
        struct SomeOtherError: Error {}
        #expect(!isImagePullFailure(SomeOtherError()))
    }
}
