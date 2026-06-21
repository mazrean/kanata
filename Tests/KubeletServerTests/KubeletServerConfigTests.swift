import Foundation
import Testing

@testable import KubeletServer

@Suite("KubeletServerConfig")
struct KubeletServerConfigTests {

    @Test("default values are correct")
    func defaultValues() {
        let config = KubeletServerConfig()
        #expect(config.host == "0.0.0.0")
        #expect(config.port == 10250)
        #expect(config.certIP == nil)
        #expect(config.certValidDays == 3650)
    }

    @Test("custom values can be specified")
    func customValues() {
        let config = KubeletServerConfig(
            host: "127.0.0.1",
            port: 9090,
            certIP: "192.168.1.10",
            certValidDays: 365
        )
        #expect(config.host == "127.0.0.1")
        #expect(config.port == 9090)
        #expect(config.certIP == "192.168.1.10")
        #expect(config.certValidDays == 365)
    }
}
