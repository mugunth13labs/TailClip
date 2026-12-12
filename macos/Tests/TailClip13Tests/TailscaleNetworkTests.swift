import Testing
@testable import TailClip13

@Suite
struct TailscaleNetworkTests {
    @Test
    func tailscaleCGNATBoundaryChecks() {
        #expect(TailscaleNetworkMonitor.isTailscaleCGNAT("100.64.0.0"))
        #expect(TailscaleNetworkMonitor.isTailscaleCGNAT("100.64.0.1"))
        #expect(TailscaleNetworkMonitor.isTailscaleCGNAT("100.100.100.100"))
        #expect(TailscaleNetworkMonitor.isTailscaleCGNAT("100.127.255.255"))

        #expect(!TailscaleNetworkMonitor.isTailscaleCGNAT("100.63.255.255"))
        #expect(!TailscaleNetworkMonitor.isTailscaleCGNAT("100.128.0.0"))
        #expect(!TailscaleNetworkMonitor.isTailscaleCGNAT("127.0.0.1"))
        #expect(!TailscaleNetworkMonitor.isTailscaleCGNAT("192.168.1.10"))
        #expect(!TailscaleNetworkMonitor.isTailscaleCGNAT("not-an-ip"))
    }

    @Test
    func resolvePairingHost() {
        #expect(
            TailscaleNetworkMonitor.resolvePairingHost(bindAddress: "127.0.0.1", fallbackHost: "Mac") == "127.0.0.1"
        )
        #expect(
            TailscaleNetworkMonitor.resolvePairingHost(bindAddress: "100.64.12.34", fallbackHost: "Mac") == "100.64.12.34"
        )
        #expect(
            TailscaleNetworkMonitor.resolvePairingHost(bindAddress: "0.0.0.0", fallbackHost: "Mac") == "Mac"
        )
        #expect(
            TailscaleNetworkMonitor.resolvePairingHost(bindAddress: "", fallbackHost: "Mac") == "Mac"
        )
    }

    @Test
    func monitorStartStopDoesNotCrash() {
        let monitor = TailscaleNetworkMonitor { _ in }
        monitor.start()
        monitor.stop()
        monitor.stop()
    }
}
