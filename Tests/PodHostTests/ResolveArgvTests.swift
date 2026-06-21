// Four-quadrant tests for PodShimService.resolveArgv.
// Verifies the merge rules between k8s command/args (ENTRYPOINT/CMD override) and image Entrypoint/Cmd.
import Testing

@testable import PodHost

@Suite("PodShimService.resolveArgv")
struct ResolveArgvTests {
    private let entrypoint = ["/traefik"]
    private let cmd = ["--help"]

    @available(macOS 26.0, *)
    @Test("empty command + empty args → imageEntrypoint + imageCmd")
    func bothEmpty() {
        let argv = PodShimService.resolveArgv(
            command: [], args: [], imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/traefik", "--help"])
    }

    @available(macOS 26.0, *)
    @Test("empty command + args present → imageEntrypoint + args (image Cmd discarded; Traefik regression)")
    func argsOnly() {
        let argv = PodShimService.resolveArgv(
            command: [], args: ["--entrypoints.web.address=:80"],
            imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/traefik", "--entrypoints.web.address=:80"])
    }

    @available(macOS 26.0, *)
    @Test("command present + empty args → command (image Cmd discarded)")
    func commandOnly() {
        let argv = PodShimService.resolveArgv(
            command: ["/bin/myapp"], args: [], imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/bin/myapp"])
    }

    @available(macOS 26.0, *)
    @Test("command present + args present → command + args")
    func commandAndArgs() {
        let argv = PodShimService.resolveArgv(
            command: ["/bin/myapp"], args: ["--flag", "x"],
            imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/bin/myapp", "--flag", "x"])
    }

    @available(macOS 26.0, *)
    @Test("all empty → [sh] fallback")
    func allEmptyFallback() {
        let argv = PodShimService.resolveArgv(
            command: [], args: [], imageEntrypoint: [], imageCmd: []
        )
        #expect(argv == ["sh"])
    }

    @available(macOS 26.0, *)
    @Test("when command is specified, command is used even without image config (even if empty)")
    func commandWithEmptyImageConfig() {
        // bootVM's command-specified path passes [] for imageEntrypoint/imageCmd.
        let argv = PodShimService.resolveArgv(
            command: ["/bin/myapp"], args: ["--flag"],
            imageEntrypoint: [], imageCmd: []
        )
        #expect(argv == ["/bin/myapp", "--flag"])
    }
}
