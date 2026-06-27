import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import NIOCore
import Testing

@testable import KubeletServer

// MARK: - Helper

/// Builds a test Request from a query string.
private func makeRequest(queryString: String) -> Request {
    let uriStr = "/exec/default/pod/container?\(queryString)"
    return Request(
        head: .init(
            method: .get,
            scheme: "https",
            authority: "localhost",
            path: uriStr,
            headerFields: [:]
        ),
        body: .init(buffer: ByteBuffer())
    )
}

@Suite("ExecQueryParser")
struct ExecQueryParserTests {

    // MARK: - formDecode

    @Test("formDecode: converts + to space")
    func formDecodePlus() {
        let result = formDecode(Substring("hello+world"))
        #expect(result == "hello world")
    }

    @Test("formDecode: converts %20 to space")
    func formDecodePercent() {
        let result = formDecode(Substring("hello%20world"))
        #expect(result == "hello world")
    }

    @Test("formDecode: no conversion needed")
    func formDecodeNoChange() {
        let result = formDecode(Substring("echo"))
        #expect(result == "echo")
    }

    @Test("formDecode: mix of + and %20")
    func formDecodeMixed() {
        let result = formDecode(Substring("hello+world%20foo"))
        #expect(result == "hello world foo")
    }

    // MARK: - parseExecQuery: command

    @Test("parseExecQuery: no command → default /bin/sh")
    func defaultCommand() {
        let req = makeRequest(queryString: "")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.command == ["/bin/sh"])
        #expect(params.containerName == "app")
    }

    @Test("parseExecQuery: command=echo")
    func singleCommand() {
        let req = makeRequest(queryString: "command=echo")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.command == ["echo"])
    }

    @Test("parseExecQuery: multiple command keys split command and arguments")
    func multipleCommandKeys() {
        let req = makeRequest(queryString: "command=echo&command=hello&command=world")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.command == ["echo", "hello", "world"])
    }

    @Test("parseExecQuery: command with space-containing argument (+ encoded)")
    func commandWithPlusEncoding() {
        let req = makeRequest(queryString: "command=echo&command=hello+world")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.command == ["echo", "hello world"])
    }

    // MARK: - parseExecQuery: tty

    @Test("parseExecQuery: tty=true → tty=true")
    func ttyTrue() {
        let req = makeRequest(queryString: "tty=true")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.tty == true)
    }

    @Test("parseExecQuery: tty=1 → tty=true")
    func ttyOne() {
        let req = makeRequest(queryString: "tty=1")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.tty == true)
    }

    @Test("parseExecQuery: tty not specified → tty=false")
    func ttyDefault() {
        let req = makeRequest(queryString: "command=sh")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.tty == false)
    }

    // MARK: - parseExecQuery: stdin/stdout/stderr

    @Test("parseExecQuery: default is stdin/stdout/stderr all true")
    func defaultStdioFlags() {
        let req = makeRequest(queryString: "")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.stdin == true)
        #expect(params.stdout == true)
        #expect(params.stderr == true)
    }

    @Test("parseExecQuery: stdin=false → stdin=false")
    func stdinFalse() {
        let req = makeRequest(queryString: "stdin=false")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.stdin == false)
    }

    @Test("parseExecQuery: stdout=0 → stdout=false")
    func stdoutZero() {
        let req = makeRequest(queryString: "stdout=0")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.stdout == false)
    }

    @Test("parseExecQuery: stderr=false → stderr=false")
    func stderrFalse() {
        let req = makeRequest(queryString: "stderr=false")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.stderr == false)
    }

    // MARK: - parseExecQuery: containerName

    @Test("parseExecQuery: containerName is passed through as ExecParams.containerName")
    func containerNamePassthrough() {
        let req = makeRequest(queryString: "")
        let params = parseExecQuery(req, containerName: "my-container")
        #expect(params.containerName == "my-container")
    }
}
