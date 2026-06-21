// PodShimService.resolveArgv の 4 象限テスト。
// k8s command/args (ENTRYPOINT/CMD override) と image Entrypoint/Cmd のマージ規約を検証する。
import Testing

@testable import PodHost

@Suite("PodShimService.resolveArgv")
struct ResolveArgvTests {
    private let entrypoint = ["/traefik"]
    private let cmd = ["--help"]

    @available(macOS 26.0, *)
    @Test("command 空 + args 空 → imageEntrypoint + imageCmd")
    func bothEmpty() {
        let argv = PodShimService.resolveArgv(
            command: [], args: [], imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/traefik", "--help"])
    }

    @available(macOS 26.0, *)
    @Test("command 空 + args 有 → imageEntrypoint + args (image Cmd は破棄。Traefik 回帰)")
    func argsOnly() {
        let argv = PodShimService.resolveArgv(
            command: [], args: ["--entrypoints.web.address=:80"],
            imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/traefik", "--entrypoints.web.address=:80"])
    }

    @available(macOS 26.0, *)
    @Test("command 有 + args 空 → command (image Cmd は破棄)")
    func commandOnly() {
        let argv = PodShimService.resolveArgv(
            command: ["/bin/myapp"], args: [], imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/bin/myapp"])
    }

    @available(macOS 26.0, *)
    @Test("command 有 + args 有 → command + args")
    func commandAndArgs() {
        let argv = PodShimService.resolveArgv(
            command: ["/bin/myapp"], args: ["--flag", "x"],
            imageEntrypoint: entrypoint, imageCmd: cmd
        )
        #expect(argv == ["/bin/myapp", "--flag", "x"])
    }

    @available(macOS 26.0, *)
    @Test("全て空 → [sh] フォールバック")
    func allEmptyFallback() {
        let argv = PodShimService.resolveArgv(
            command: [], args: [], imageEntrypoint: [], imageCmd: []
        )
        #expect(argv == ["sh"])
    }

    @available(macOS 26.0, *)
    @Test("command 指定時は image config を渡さなくても (空でも) command が使われる")
    func commandWithEmptyImageConfig() {
        // bootVM の command 指定経路は imageEntrypoint/imageCmd に [] を渡す。
        let argv = PodShimService.resolveArgv(
            command: ["/bin/myapp"], args: ["--flag"],
            imageEntrypoint: [], imageCmd: []
        )
        #expect(argv == ["/bin/myapp", "--flag"])
    }
}
