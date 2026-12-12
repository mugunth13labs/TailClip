import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TailClip13

private final class EdgeCaseEventCollector: ServerEventHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var _clients: [ConnectedClientInfo] = []
    private var _clips: [InboundClip] = []
    private var _progress: [TransferProgress] = []
    private var _outcomes: [TransferOutcome] = []

    var clients: [ConnectedClientInfo] {
        lock.lock()
        defer { lock.unlock() }
        return _clients
    }

    var clips: [InboundClip] {
        lock.lock()
        defer { lock.unlock() }
        return _clips
    }

    var progress: [TransferProgress] {
        lock.lock()
        defer { lock.unlock() }
        return _progress
    }

    var outcomes: [TransferOutcome] {
        lock.lock()
        defer { lock.unlock() }
        return _outcomes
    }

    func serverDidUpdateClients(_ clients: [ConnectedClientInfo]) {
        lock.lock()
        _clients = clients
        lock.unlock()
    }

    func serverDidReceiveClip(_ clip: InboundClip) {
        lock.lock()
        _clips.append(clip)
        lock.unlock()
    }

    func serverDidUpdateTransferProgress(_ progress: TransferProgress) {
        lock.lock()
        _progress.append(progress)
        lock.unlock()
    }

    func serverDidFinishTransfer(_ outcome: TransferOutcome) {
        lock.lock()
        _outcomes.append(outcome)
        lock.unlock()
    }
}

@Suite
struct ParityAndEdgeCaseTests {
    private func makeEnv() throws -> (
        root: URL,
        config: TailClipConfig,
        token: String,
        staging: TransferStaging,
        collector: EdgeCaseEventCollector,
        server: HTTPWebSocketServer
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailclip13-edge-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let home = root.appendingPathComponent("home", isDirectory: true)
        let downloads = root.appendingPathComponent("downloads", isDirectory: true)

        let config = try TailClipConfig.load(environment: [
            "TAILCLIP13_HOME": home.path,
            "TAILCLIP13_DOWNLOADS": downloads.path,
            "TAILCLIP13_BIND": "127.0.0.1",
            "TAILCLIP13_PORT": "0"
        ])
        let token = try config.loadOrCreateToken()
        let staging = TransferStaging(ttlSeconds: 120)
        let collector = EdgeCaseEventCollector()
        let server = HTTPWebSocketServer(
            config: config,
            bindAddress: "127.0.0.1",
            port: 0,
            token: token,
            staging: staging,
            eventHandler: collector
        )
        return (root, config, token, staging, collector, server)
    }

    @Test
    func queryTokenCaseSensitivityAndHeaderPrecedence() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort
        let session = URLSession(configuration: .ephemeral)

        // Uppercase token value in ?token= should be accepted (case-insensitive hex token)
        let upperTokenURL = URL(string: "http://127.0.0.1:\(port)/health?token=\(env.token.uppercased())")!
        let (_, upperResp) = try await session.data(from: upperTokenURL)
        #expect((upperResp as? HTTPURLResponse)?.statusCode == 200)

        // Uppercase query parameter key ?TOKEN= should be rejected (query key is case-sensitive)
        let upperKeyURL = URL(string: "http://127.0.0.1:\(port)/health?TOKEN=\(env.token)")!
        let (_, upperKeyResp) = try await session.data(from: upperKeyURL)
        #expect((upperKeyResp as? HTTPURLResponse)?.statusCode == 401)

        // Wrong Authorization: Bearer takes precedence over valid ?token= query param -> 401
        var conflictReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health?token=\(env.token)")!)
        conflictReq.setValue("Bearer \(String(repeating: "f", count: 64))", forHTTPHeaderField: "Authorization")
        let (_, conflictResp) = try await session.data(for: conflictReq)
        #expect((conflictResp as? HTTPURLResponse)?.statusCode == 401)
    }

    @Test
    func zeroByteFileTransferBothDirections() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort
        let session = URLSession(configuration: .ephemeral)

        // 1. Mac -> Android 0-byte staged file and 0-byte staged data
        let wsFD = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(wsFD) }
        try await waitUntil(timeout: 2.0) { env.collector.clients.count == 1 }
        let clientID = try #require(env.server.connectedClients().first?.id)

        let emptyFile = env.root.appendingPathComponent("empty.bin")
        try Data().write(to: emptyFile)

        let batchID = try #require(env.server.stageAndOffer(
            kind: .file,
            payload: .file(
                url: emptyFile,
                filename: "empty.bin",
                mime: "application/octet-stream",
                size: 0,
                deleteAfterCompletion: true
            ),
            targetSessionIDs: [clientID]
        ))

        let offerFrame = try readWSFrame(fd: wsFD)
        let offerJSON = try JSONSerialization.jsonObject(with: offerFrame.payload) as? [String: Any]
        #expect((offerJSON?["size"] as? NSNumber)?.int64Value == 0)
        let offerID = try #require(offerJSON?["id"] as? String)

        var dlReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transfer/\(offerID)")!)
        dlReq.setValue("Bearer \(env.token)", forHTTPHeaderField: "Authorization")
        let (dlData, dlResp) = try await session.data(for: dlReq)
        let httpResp = try #require(dlResp as? HTTPURLResponse)
        #expect(httpResp.statusCode == 200)
        #expect(httpResp.value(forHTTPHeaderField: "Content-Length") == "0")
        #expect(dlData.isEmpty)

        try await waitUntil(timeout: 2.0) {
            env.collector.outcomes.contains { $0.transferID == batchID && $0.success }
        }
        #expect(!FileManager.default.fileExists(atPath: emptyFile.path))

        // 2. Android -> Mac 0-byte POST /clip with Expect: 100-continue and X-Filename
        let fd = try connectTCP(port: port)
        defer { close(fd) }
        let req =
            "POST /clip HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Authorization: Bearer \(env.token)\r\n" +
            "Content-Type: text/plain; charset=utf-8\r\n" +
            "X-Filename: empty.txt\r\n" +
            "X-Device-Name: Pixel%209\r\n" +
            "Expect: 100-continue\r\n" +
            "Content-Length: 0\r\n\r\n"
        try writeAll(fd: fd, data: Data(req.utf8))
        let responseBytes = try readUntilEOF(fd: fd)
        let responseText = String(data: responseBytes, encoding: .utf8) ?? ""
        #expect(responseText.contains("100 Continue"))
        #expect(responseText.contains("200 OK"))
        #expect(responseText.contains(#""bytes":0"#))

        try await waitUntil(timeout: 2.0) { env.collector.clips.count == 1 }
        if case .file(let savedURL, let filename, _, let size, let device) = env.collector.clips[0] {
            #expect(filename == "empty.txt")
            #expect(size == 0)
            #expect(device == "Pixel 9")
            #expect((try Data(contentsOf: savedURL)).isEmpty)
        } else {
            Issue.record("Expected InboundClip.file for 0-byte upload with X-Filename")
        }

        let downloadItems = try FileManager.default.contentsOfDirectory(atPath: env.config.downloadsDirectory.path)
        #expect(!downloadItems.contains { $0.hasPrefix(".tmp-") })
    }

    @Test
    func largeOver64KBDataDownloadAndNonASCIIFilename() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort
        let session = URLSession(configuration: .ephemeral)

        let wsFD = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209%20%E2%80%94%20Test")
        defer { close(wsFD) }
        try await waitUntil(timeout: 2.0) { env.collector.clients.count == 1 }
        let client = try #require(env.server.connectedClients().first)
        #expect(client.name == "Pixel 9 — Test")

        // 300 KB (> 256 KB & > 4 x 64 KB chunks) in-memory .data payload with non-ASCII filename
        let payload = Data((0..<300_000).map { UInt8($0 & 0xFF) })
        let expectedName = "résumé 日本語.pdf"
        let batchID = try #require(env.server.stageAndOffer(
            kind: .file,
            payload: .data(data: payload, filename: expectedName, mime: "application/pdf"),
            targetSessionIDs: [client.id]
        ))

        let offerFrame = try readWSFrame(fd: wsFD)
        let offerJSON = try JSONSerialization.jsonObject(with: offerFrame.payload) as? [String: Any]
        #expect(offerJSON?["filename"] as? String == expectedName)
        #expect((offerJSON?["size"] as? NSNumber)?.intValue == payload.count)
        let offerID = try #require(offerJSON?["id"] as? String)

        var dlReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transfer/\(offerID)")!)
        dlReq.setValue("Bearer \(env.token)", forHTTPHeaderField: "Authorization")
        let (dlData, dlResp) = try await session.data(for: dlReq)
        let httpResp = try #require(dlResp as? HTTPURLResponse)
        #expect(httpResp.statusCode == 200)
        #expect(httpResp.value(forHTTPHeaderField: "Content-Length") == "\(payload.count)")
        #expect(dlData == payload)

        try await waitUntil(timeout: 2.0) {
            env.collector.outcomes.contains { $0.transferID == batchID && $0.success }
        }
    }

    @Test
    func allNPartialRejectionAndAllRejectedOverWebSocket() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort
        let session = URLSession(configuration: .ephemeral)

        let fd1 = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(fd1) }
        let fd2 = try openWebSocket(port: port, token: env.token, deviceName: "Galaxy%20S25")
        defer { close(fd2) }
        try await waitUntil(timeout: 2.0) { env.collector.clients.count == 2 }

        let clients = env.server.connectedClients()
        let c1 = try #require(clients.first { $0.name == "Pixel 9" })
        let c2 = try #require(clients.first { $0.name == "Galaxy S25" })

        // Part A: Device 1 rejects (insufficient_space), Device 2 downloads successfully
        let stagedA = env.root.appendingPathComponent("partial-reject.bin")
        let bytesA = Data(repeating: 0x7E, count: 70_000)
        try bytesA.write(to: stagedA)

        let batchA = try #require(env.server.stageAndOffer(
            kind: .file,
            payload: .file(
                url: stagedA,
                filename: "partial-reject.bin",
                mime: "application/octet-stream",
                size: UInt64(bytesA.count),
                deleteAfterCompletion: true
            ),
            targetSessionIDs: [c1.id, c2.id]
        ))

        let offer1JSON = try JSONSerialization.jsonObject(with: try readWSFrame(fd: fd1).payload) as? [String: Any]
        let offer2JSON = try JSONSerialization.jsonObject(with: try readWSFrame(fd: fd2).payload) as? [String: Any]
        let offer1 = try #require(offer1JSON?["id"] as? String)
        let offer2 = try #require(offer2JSON?["id"] as? String)

        let rejectMsg = """
        {"type":"transfer_rejected","id":"\(offer1)","reason":"insufficient_space","available_bytes":1000,"required_bytes":52498800}
        """
        try sendWSFrame(fd: fd1, opcode: 0x1, payload: Data(rejectMsg.utf8))
        try await Task.sleep(nanoseconds: 100_000_000)

        // Staged file MUST still exist for Device 2
        #expect(FileManager.default.fileExists(atPath: stagedA.path))
        #expect(env.staging.activeBatchCount() == 1)

        var dlReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transfer/\(offer2)")!)
        dlReq.setValue("Bearer \(env.token)", forHTTPHeaderField: "Authorization")
        let (dlData, dlResp) = try await session.data(for: dlReq)
        #expect((dlResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(dlData == bytesA)

        try await waitUntil(timeout: 2.0) {
            env.collector.outcomes.contains { $0.transferID == batchA }
        }
        let outcomeA = try #require(env.collector.outcomes.first { $0.transferID == batchA })
        #expect(outcomeA.success)
        #expect(outcomeA.message.contains("Sent with warnings"))
        #expect(outcomeA.message.contains("Pixel 9"))
        #expect(!FileManager.default.fileExists(atPath: stagedA.path))

        // Part B: Both targets reject -> overall failure outcome and cleanup
        let stagedB = env.root.appendingPathComponent("all-reject.bin")
        try Data("reject-all".utf8).write(to: stagedB)

        let batchB = try #require(env.server.stageAndOffer(
            kind: .file,
            payload: .file(
                url: stagedB,
                filename: "all-reject.bin",
                mime: "application/octet-stream",
                size: 10,
                deleteAfterCompletion: true
            ),
            targetSessionIDs: [c1.id, c2.id]
        ))

        let b1 = try #require((try JSONSerialization.jsonObject(with: try readWSFrame(fd: fd1).payload) as? [String: Any])?["id"] as? String)
        let b2 = try #require((try JSONSerialization.jsonObject(with: try readWSFrame(fd: fd2).payload) as? [String: Any])?["id"] as? String)

        try sendWSFrame(fd: fd1, opcode: 0x1, payload: Data(#"{"type":"transfer_rejected","id":"\#(b1)","reason":"insufficient_space","available_bytes":100,"required_bytes":52428810}"#.utf8))
        try sendWSFrame(fd: fd2, opcode: 0x1, payload: Data(#"{"type":"transfer_rejected","id":"\#(b2)","reason":"user_declined"}"#.utf8))

        try await waitUntil(timeout: 2.0) {
            env.collector.outcomes.contains { $0.transferID == batchB }
        }
        let outcomeB = try #require(env.collector.outcomes.first { $0.transferID == batchB })
        #expect(!outcomeB.success)
        #expect(!FileManager.default.fileExists(atPath: stagedB.path))
    }

    @Test
    func wsDisconnectMidHTTPDownloadPinsPayloadAndCompletes() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let wsFD = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        var wsClosed = false
        defer { if !wsClosed { close(wsFD) } }
        try await waitUntil(timeout: 2.0) { env.collector.clients.count == 1 }
        let clientID = try #require(env.server.connectedClients().first?.id)

        let payloadBytes = Data((0..<(2 * 1024 * 1024)).map { UInt8($0 & 0xFF) })
        let stagedFile = env.root.appendingPathComponent("mid-ws-drop.bin")
        try payloadBytes.write(to: stagedFile)

        let batchID = try #require(env.server.stageAndOffer(
            kind: .file,
            payload: .file(
                url: stagedFile,
                filename: "mid-ws-drop.bin",
                mime: "application/octet-stream",
                size: UInt64(payloadBytes.count),
                deleteAfterCompletion: true
            ),
            targetSessionIDs: [clientID]
        ))

        let offerJSON = try JSONSerialization.jsonObject(with: try readWSFrame(fd: wsFD).payload) as? [String: Any]
        let offerID = try #require(offerJSON?["id"] as? String)

        let dlFD = try connectTCP(port: port, recvBufSize: 8192)
        defer { close(dlFD) }
        let httpReq =
            "GET /transfer/\(offerID) HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Authorization: Bearer \(env.token)\r\n" +
            "Connection: close\r\n\r\n"
        try writeAll(fd: dlFD, data: Data(httpReq.utf8))

        let (headerText, initialBody) = try readHTTPHeadersAndPrefix(fd: dlFD)
        #expect(headerText.contains("200 OK"))
        #expect(headerText.contains("Content-Length: \(payloadBytes.count)"))
        #expect(!initialBody.isEmpty)

        // Drop WS mid-HTTP download
        close(wsFD)
        wsClosed = true

        try await waitUntil(timeout: 2.0) { env.collector.clients.isEmpty }
        #expect(FileManager.default.fileExists(atPath: stagedFile.path))
        #expect(env.staging.activeBatchCount() == 1)

        var fullBody = initialBody
        fullBody.append(try readUntilEOF(fd: dlFD))
        #expect(fullBody == payloadBytes)

        try await waitUntil(timeout: 2.0) {
            env.collector.outcomes.contains { $0.transferID == batchID && $0.success }
        }
        #expect(!FileManager.default.fileExists(atPath: stagedFile.path))
        #expect(env.staging.activeBatchCount() == 0)
    }

    @Test
    func allNSiblingDisconnectWhileOtherStreamsCompletesBatchOutcome() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let ws1 = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(ws1) }
        let ws2 = try openWebSocket(port: port, token: env.token, deviceName: "Galaxy%20S25")
        var ws2Closed = false
        defer { if !ws2Closed { close(ws2) } }

        try await waitUntil(timeout: 2.0) { env.collector.clients.count == 2 }
        let clients = env.server.connectedClients()
        let c1 = try #require(clients.first { $0.name == "Pixel 9" })
        let c2 = try #require(clients.first { $0.name == "Galaxy S25" })

        let payloadBytes = Data((0..<(4 * 1024 * 1024)).map { UInt8($0 & 0xFF) })
        let stagedFile = env.root.appendingPathComponent("sibling-drop.bin")
        try payloadBytes.write(to: stagedFile)

        let batchID = try #require(env.server.stageAndOffer(
            kind: .file,
            payload: .file(
                url: stagedFile,
                filename: "sibling-drop.bin",
                mime: "application/octet-stream",
                size: UInt64(payloadBytes.count),
                deleteAfterCompletion: true
            ),
            targetSessionIDs: [c1.id, c2.id]
        ))

        let offer1 = try #require((try JSONSerialization.jsonObject(with: try readWSFrame(fd: ws1).payload) as? [String: Any])?["id"] as? String)
        _ = try readWSFrame(fd: ws2)

        // Device 1 starts HTTP download (throttled socket buffer so stream remains active)
        let dlFD1 = try connectTCP(port: port, recvBufSize: 8192)
        defer { close(dlFD1) }
        let req1 =
            "GET /transfer/\(offer1) HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Authorization: Bearer \(env.token)\r\n" +
            "Connection: close\r\n\r\n"
        try writeAll(fd: dlFD1, data: Data(req1.utf8))
        let (hdr1, prefix1) = try readHTTPHeadersAndPrefix(fd: dlFD1)
        #expect(hdr1.contains("200 OK"))
        #expect(!prefix1.isEmpty)

        // Device 2 disconnects its WS before ever starting HTTP download
        close(ws2)
        ws2Closed = true
        try await waitUntil(timeout: 2.0) { env.collector.clients.count == 1 }

        // Drain Device 1 download to completion
        var full1 = prefix1
        full1.append(try readUntilEOF(fd: dlFD1))
        #expect(full1 == payloadBytes)

        // Batch outcome MUST fire once Device 1 finishes and Device 2 is already disconnected
        try await waitUntil(timeout: 2.0) {
            env.collector.outcomes.contains { $0.transferID == batchID && $0.success }
        }
        #expect(!FileManager.default.fileExists(atPath: stagedFile.path))
        #expect(env.staging.activeBatchCount() == 0)
    }

    // MARK: - Helpers

    private func waitUntil(timeout: TimeInterval, condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func connectTCP(port: UInt16, recvBufSize: Int32? = nil) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        if var bufSize = recvBufSize {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        }

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")

        let res = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res != 0 {
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED)
        }
        return fd
    }

    private func writeAll(fd: Int32, data: Data) throws {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { ptr in
                send(fd, ptr.baseAddress!.advanced(by: sent), data.count - sent, 0)
            }
            if n <= 0 { throw POSIXError(.EPIPE) }
            sent += n
        }
    }

    private func readAvailable(fd: Int32) throws -> Data {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &buf, buf.count, 0)
        if n <= 0 { throw POSIXError(.EIO) }
        return Data(buf[0..<n])
    }

    private func readHTTPHeadersAndPrefix(fd: Int32) throws -> (String, Data) {
        var acc = Data()
        let sep = Data("\r\n\r\n".utf8)
        while true {
            acc.append(try readAvailable(fd: fd))
            if let range = acc.range(of: sep) {
                let hdr = String(data: acc[..<range.lowerBound], encoding: .utf8) ?? ""
                var body = Data(acc[range.upperBound...])
                if body.isEmpty {
                    body.append(try readAvailable(fd: fd))
                }
                return (hdr, body)
            }
        }
    }

    private func readUntilEOF(fd: Int32) throws -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    private func openWebSocket(port: UInt16, token: String, deviceName: String) throws -> Int32 {
        let fd = try connectTCP(port: port)
        let req =
            "GET /ws?token=\(token) HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
            "Sec-WebSocket-Version: 13\r\n" +
            "X-Device-Name: \(deviceName)\r\n\r\n"
        try writeAll(fd: fd, data: Data(req.utf8))
        let respData = try readAvailable(fd: fd)
        let respStr = String(data: respData, encoding: .utf8) ?? ""
        #expect(respStr.contains("101 Switching Protocols"))
        return fd
    }

    private func sendWSFrame(fd: Int32, opcode: UInt8, payload: Data) throws {
        var frame = Data()
        frame.append(0x80 | opcode)
        let maskKey: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        if payload.count <= 125 {
            frame.append(0x80 | UInt8(payload.count))
        } else {
            frame.append(0x80 | 126)
            var len16 = UInt16(payload.count).bigEndian
            frame.append(Data(bytes: &len16, count: 2))
        }
        frame.append(contentsOf: maskKey)
        for (i, byte) in payload.enumerated() {
            frame.append(byte ^ maskKey[i & 3])
        }
        try writeAll(fd: fd, data: frame)
    }

    private func readExact(fd: Int32, count: Int) throws -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: count)
        while out.count < count {
            let n = recv(fd, &buf, count - out.count, 0)
            if n <= 0 { throw POSIXError(.ECONNRESET) }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    private func readWSFrame(fd: Int32) throws -> (opcode: UInt8, payload: Data) {
        let header = try readExact(fd: fd, count: 2)
        let opcode = header[0] & 0x0F
        let len7 = Int(header[1] & 0x7F)
        let payloadLen: Int
        if len7 == 126 {
            let ext = try readExact(fd: fd, count: 2)
            payloadLen = Int((UInt16(ext[0]) << 8) | UInt16(ext[1]))
        } else if len7 == 127 {
            let ext = try readExact(fd: fd, count: 8)
            var len64: UInt64 = 0
            for b in ext { len64 = (len64 << 8) | UInt64(b) }
            payloadLen = Int(len64)
        } else {
            payloadLen = len7
        }
        let payload = payloadLen > 0 ? try readExact(fd: fd, count: payloadLen) : Data()
        return (opcode, payload)
    }
}
