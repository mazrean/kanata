import Testing
@testable import KanataCore

@Suite("BootEnvironment")
struct BootEnvironmentTests {

    @Test("bootEnvironment() returns provided kernelPath")
    func kernelPathPreserved() {
        let env = bootEnvironment(kernelPath: "/tmp/vmlinux")
        #expect(env.kernelPath == "/tmp/vmlinux")
    }

    @Test("bootEnvironment() uses default kernel path when none given")
    func defaultKernelPath() {
        let env = bootEnvironment()
        #expect(env.kernelPath == ".artifacts/kernel/vmlinux")
    }
}
