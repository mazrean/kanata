import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import NIOCore
import Testing
@testable import KubeletServer

// MARK: - Helper

/// テスト用の Request をクエリ文字列から組み立てる。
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

    @Test("formDecode: + をスペースに変換する")
    func formDecodePlus() {
        let result = formDecode(Substring("hello+world"))
        #expect(result == "hello world")
    }

    @Test("formDecode: %20 をスペースに変換する")
    func formDecodePercent() {
        let result = formDecode(Substring("hello%20world"))
        #expect(result == "hello world")
    }

    @Test("formDecode: 変換なし")
    func formDecodeNoChange() {
        let result = formDecode(Substring("echo"))
        #expect(result == "echo")
    }

    @Test("formDecode: + と %20 の混在")
    func formDecodeMixed() {
        let result = formDecode(Substring("hello+world%20foo"))
        #expect(result == "hello world foo")
    }

    // MARK: - parseExecQuery: command

    @Test("parseExecQuery: コマンドなし → デフォルト /bin/sh")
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

    @Test("parseExecQuery: command 複数キーでコマンドと引数を分割")
    func multipleCommandKeys() {
        let req = makeRequest(queryString: "command=echo&command=hello&command=world")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.command == ["echo", "hello", "world"])
    }

    @Test("parseExecQuery: command でスペース含む引数(+ エンコード)")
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

    @Test("parseExecQuery: tty 未指定 → tty=false")
    func ttyDefault() {
        let req = makeRequest(queryString: "command=sh")
        let params = parseExecQuery(req, containerName: "app")
        #expect(params.tty == false)
    }

    // MARK: - parseExecQuery: stdin/stdout/stderr

    @Test("parseExecQuery: デフォルトは stdin/stdout/stderr すべて true")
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

    @Test("parseExecQuery: containerName がそのまま ExecParams.containerName に入る")
    func containerNamePassthrough() {
        let req = makeRequest(queryString: "")
        let params = parseExecQuery(req, containerName: "my-container")
        #expect(params.containerName == "my-container")
    }
}
