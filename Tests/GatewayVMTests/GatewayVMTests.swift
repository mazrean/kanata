// GatewayVMTests — GatewayVM のユニットテスト
//
// G1: GatewayVM の実起動テストは VM ブートを必要とするため e2e-m7 でカバーする。
// ここでは GatewayControl プロトコルの型検証のみ行う。

import GatewayVM
import Logging
import PodRuntime
import Testing

@Suite("GatewayVM")
struct GatewayVMTests {
    @Test("GatewayVM conforms to GatewayControl")
    @available(macOS 26.0, *)
    func gatewayVMConformsToGatewayControl() async throws {
        // コンパイル時型チェック: GatewayVM が GatewayControl プロトコルを実装していること
        let runtime = PodRuntimeImpl(
            shimBinary: "/nonexistent/shim",
            kernelPath: "/nonexistent/kernel",
            logger: Logger(label: "test.runtime")
        )
        let _: any GatewayControl = GatewayVM(
            natKernelPath: "/nonexistent/kernel",
            podSubnet: "192.168.210.0",
            podRuntime: runtime,
            logger: Logger(label: "test.gateway")
        )
    }
}
