import Foundation
import Testing
@testable import TailClip13

@Suite
struct ControlIPCTests {
    private func makeTempDir() throws -> URL {
        // Keep path short enough for Unix domain socket sun_path (104 bytes)
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tc13-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test
    func controlSocketRoundTripAndPermissions() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sockURL = tempDir.appendingPathComponent("control.sock")
        let clientID = UUID()
        let fixedDate = Date(timeIntervalSince1970: 1_765_537_200)

        let server = ControlIPCServer(socketURL: sockURL) { req in
            if req.command == "pair" && req.rotate == true {
                return ControlResponse(
                    ok: true,
                    paused: false,
                    host: "TestMac",
                    bind: "127.0.0.1",
                    port: 9913,
                    pairingURI: "tailclip13://pair?host=127.0.0.1&port=9913&token=rotated&name=TestMac",
                    clients: [ConnectedClientInfo(id: clientID, name: "Pixel 9", freeBytes: 42_000_000, connectedAt: fixedDate)],
                    memoryBytes: 14_889_779,
                    error: nil
                )
            }
            return ControlResponse(ok: true, paused: true, host: "TestMac", bind: "127.0.0.1", port: 9913)
        }

        try server.start()
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: sockURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let pairResp = try ControlIPCClient.send(ControlRequest(command: "pair", rotate: true), to: sockURL)
        #expect(pairResp.ok)
        #expect(pairResp.host == "TestMac")
        #expect(pairResp.bind == "127.0.0.1")
        #expect(pairResp.port == 9913)
        #expect(pairResp.pairingURI == "tailclip13://pair?host=127.0.0.1&port=9913&token=rotated&name=TestMac")
        #expect(pairResp.clients.count == 1)
        #expect(pairResp.clients.first?.name == "Pixel 9")
        #expect(pairResp.clients.first?.freeBytes == 42_000_000)
        #expect(pairResp.memoryBytes == 14_889_779)
        #expect(ProcessMetrics.memoryFootprintBytes() > 0)
        #expect(ProcessMetrics.formattedMemory(14_889_779) == "14.2 MB")

        let statusResp = try ControlIPCClient.send(ControlRequest(command: "status"), to: sockURL)
        #expect(statusResp.ok)
        #expect(statusResp.paused)
    }
}
