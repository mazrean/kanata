// PKIFixture — one PKI suite shared by every test that only needs existing PKI files.
//
// ensurePKI generates RSA-2048 keys synchronously. Swift Testing runs tests in parallel on the
// cooperative thread pool, so calling it from each test keeps every pool thread busy for tens of
// seconds and starves unrelated async tests until their polling deadlines expire (issue seen on CI).
// Generate once and copy the files into each test's own directory instead.

import ControlPlane
import Foundation
import Logging

enum PKIFixture {
    static let apiserverIP = "192.168.210.2"
    static let etcdIP = "192.168.210.3"

    private static let source = Result<String, any Error> {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pki-fixture-\(UUID().uuidString)")
            .path
        try PKIBootstrapper.ensurePKI(
            pkiDir: dir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: Logger(label: "test.pki.fixture")
        )
        return dir
    }

    /// Copies the shared PKI files into pkiDir, creating the directory if needed.
    static func populate(_ pkiDir: String) throws {
        let sourceDir = try source.get()
        let fm = FileManager.default
        try fm.createDirectory(atPath: pkiDir, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: sourceDir) {
            try fm.copyItem(atPath: sourceDir + "/" + name, toPath: pkiDir + "/" + name)
        }
    }
}
