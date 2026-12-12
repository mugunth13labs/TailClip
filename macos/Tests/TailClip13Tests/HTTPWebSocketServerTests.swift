import CryptoKit
import Darwin
import AppKit
import Foundation
import Testing
@testable import TailClip13

private final class TestServerEventCollector: ServerEventHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var _clients: [ConnectedClientInfo] = []
    private var _clips: [InboundClip] = []
    private var _progress: [TransferProgress] = []
    private var _outcomes: [TransferOutcome] = []

    var clients: [ConnectedClientInfo] { lock.withLock { _clients } }
    var clips: [InboundClip] { lock.withLock { _clips } }
    var progress: [TransferProgress] { lock.withLock { _progress } }
    var outcomes: [TransferOutcome] { lock.withLock { _outcomes } }

    func serverDidUpdateClients(_ clients: [ConnectedClientInfo]) {
        lock.withLock { _clients = clients }
    }

    func serverDidReceiveClip(_ clip: InboundClip) {
        lock.withLock { _clips.append(clip) }
    }

    func serverDidUpdateTransferProgress(_ progress: TransferProgress) {
        lock.withLock { _progress.append(progress) }
    }

    func serverDidFinishTransfer(_ outcome: TransferOutcome) {
        lock.withLock { _outcomes.append(outcome) }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

@Suite
struct HTTPWebSocketServerTests {
    private func makeEnv() throws -> (root: URL, config: TailClipConfig, token: String, staging: TransferStaging, collector: TestServerEventCollector, server: HTTPWebSocketServer) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailclip13-http-tests-\(UUID().uuidString)", isDirectory: true)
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
        let collector = TestServerEventCollector()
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
    func constantTimeEquals() {
        #expect(HTTPWebSocketServer.constantTimeEquals("abcdef", "abcdef"))
        #expect(!HTTPWebSocketServer.constantTimeEquals("abcdef", "abcdeg"))
        #expect(!HTTPWebSocketServer.constantTimeEquals("abcdef", "abc"))
        #expect(!HTTPWebSocketServer.constantTimeEquals("", "a"))
        #expect(HTTPWebSocketServer.constantTimeEquals("", ""))
    }

    @Test
    func healthAuthAndQueryToken() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort
        #expect(port > 0)

        // Missing auth -> 401
        let unauthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        let (unauthData, unauthResp) = try await URLSession.shared.data(from: unauthURL)
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)
        let unauthJSON = try JSONSerialization.jsonObject(with: unauthData) as? [String: Any]
        #expect(unauthJSON?["error"] as? String == "unauthorized")

        // Bearer auth -> 200
        var req = URLRequest(url: unauthURL)
        req.setValue("bearer \(env.token)", forHTTPHeaderField: "authorization")
        let (okData, okResp) = try await URLSession.shared.data(for: req)
        #expect((okResp as? HTTPURLResponse)?.statusCode == 200)
        let okJSON = try JSONSerialization.jsonObject(with: okData) as? [String: Any]
        #expect(okJSON?["app"] as? String == "tailclip13")
        #expect(okJSON?["paused"] as? Bool == false)
        #expect(okJSON?["clients"] as? Int == 0)

        // Query token -> 200
        let queryURL = URL(string: "http://127.0.0.1:\(port)/health?token=\(env.token)")!
        let (_, queryResp) = try await URLSession.shared.data(from: queryURL)
        #expect((queryResp as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test
    func webSocketAndMultiDeviceAllNTransfer() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd1 = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209%20Pro")
        defer { close(fd1) }
        let fd2 = try openWebSocket(port: port, token: env.token, deviceName: "Galaxy%20S25")
        defer { close(fd2) }

        try sendWSFrame(fd: fd1, opcode: 0x1, payload: Data(#"{"type":"device_info","free_bytes":123456789}"#.utf8))
        try sendWSFrame(fd: fd2, opcode: 0x1, payload: Data(#"{"type":"device_info","free_bytes":987654321}"#.utf8))

        try await waitUntil(timeout: 2.0) { env.collector.clients.count == 2 && env.collector.clients.allSatisfy { $0.freeBytes != nil } }

        let clients = env.server.connectedClients()
        #expect(Set(clients.map(\.name)) == ["Pixel 9 Pro", "Galaxy S25"])

        // Ping -> Pong
        try sendWSFrame(fd: fd1, opcode: 0x9, payload: Data("ping-test".utf8))
        let pong = try readWSFrame(fd: fd1)
        #expect(pong.opcode == 0xA)
        #expect(String(data: pong.payload, encoding: .utf8) == "ping-test")

        // Text push
        env.server.sendText("hello android", sha256: String(repeating: "b", count: 64))
        let txt1 = try readWSFrame(fd: fd1)
        let txt2 = try readWSFrame(fd: fd2)
        #expect(txt1.opcode == 0x1)
        #expect(txt2.opcode == 0x1)
        let txtJSON = try JSONSerialization.jsonObject(with: txt1.payload) as? [String: Any]
        #expect(txtJSON?["type"] as? String == "text")
        #expect(txtJSON?["text"] as? String == "hello android")

        // Multi-device All (N) staged file offer
        let stagedFile = env.root.appendingPathComponent("payload.bin")
        let payloadBytes = Data(repeating: 0xAB, count: 150_000)
        try payloadBytes.write(to: stagedFile)

        let targetIDs = Set(clients.map(\.id))
        let batchID = env.server.stageAndOffer(
            kind: .file,
            payload: .file(url: stagedFile, filename: "payload.bin", mime: "application/octet-stream", size: UInt64(payloadBytes.count), deleteAfterCompletion: true),
            targetSessionIDs: targetIDs
        )
        #expect(batchID != nil)

        let offerFrame1 = try readWSFrame(fd: fd1)
        let offerFrame2 = try readWSFrame(fd: fd2)
        let offerJSON1 = try JSONSerialization.jsonObject(with: offerFrame1.payload) as? [String: Any]
        let offerJSON2 = try JSONSerialization.jsonObject(with: offerFrame2.payload) as? [String: Any]
        let offerID1 = try #require(offerJSON1?["id"] as? String)
        let offerID2 = try #require(offerJSON2?["id"] as? String)
        #expect(offerID1 != offerID2)

        // Device 1 downloads -> stagedFile MUST remain on disk for Device 2
        var dlReq1 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transfer/\(offerID1)")!)
        dlReq1.setValue("Bearer \(env.token)", forHTTPHeaderField: "Authorization")
        let (dlData1, dlResp1) = try await URLSession.shared.data(for: dlReq1)
        let httpResp1 = try #require(dlResp1 as? HTTPURLResponse)
        #expect(httpResp1.statusCode == 200)
        #expect(httpResp1.value(forHTTPHeaderField: "Content-Length") == "\(payloadBytes.count)")
        #expect(httpResp1.value(forHTTPHeaderField: "Content-Disposition") == #"attachment; filename="payload.bin"; filename*=UTF-8''payload.bin"#)
        #expect(dlData1 == payloadBytes)
        #expect(FileManager.default.fileExists(atPath: stagedFile.path))

        // Device 2 downloads -> now batch completes and staged temp file is deleted
        var dlReq2 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transfer/\(offerID2)")!)
        dlReq2.setValue("Bearer \(env.token)", forHTTPHeaderField: "Authorization")
        let (dlData2, dlResp2) = try await URLSession.shared.data(for: dlReq2)
        #expect((dlResp2 as? HTTPURLResponse)?.statusCode == 200)
        #expect(dlData2 == payloadBytes)

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.contains { $0.transferID == batchID && $0.success } }
        #expect(!FileManager.default.fileExists(atPath: stagedFile.path))

        // Binary frame 0x2 -> server closes with 1003
        try sendWSFrame(fd: fd1, opcode: 0x2, payload: Data([0x01, 0x02]))
        let closeFrame = try readWSFrame(fd: fd1)
        #expect(closeFrame.opcode == 0x8)
        #expect(closeFrame.payload.count >= 2)
        let code = (UInt16(closeFrame.payload[0]) << 8) | UInt16(closeFrame.payload[1])
        #expect(code == 1003)
    }

    @Test
    func clipUploadExpect100Continue507AndCleanup() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        // 1. Missing Content-Length -> 411
        let raw411 = try sendRawHTTP(
            port: port,
            request: "POST /clip HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(env.token)\r\nContent-Type: text/plain\r\n\r\n"
        )
        #expect(raw411.contains("411 Length Required"))
        #expect(raw411.contains(#"{"error":"length_required"}"#))

        // 2. Oversized Expect: 100-continue -> immediate 507 (no 100 Continue)
        let hugeLen = UInt64.max - 1024
        let raw507 = try sendRawHTTP(
            port: port,
            request: "POST /clip HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(env.token)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(hugeLen)\r\nExpect: 100-continue\r\n\r\n"
        )
        #expect(!raw507.contains("100 Continue"))
        #expect(raw507.contains("507 Insufficient Storage"))
        #expect(raw507.contains(#""error":"insufficient_space""#))

        // 3. Valid text upload with Expect: 100-continue
        let textBody = "Hello from Android!"
        let fd100 = try connectTCP(port: port)
        defer { close(fd100) }
        let hdr = "POST /clip HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(env.token)\r\nContent-Type: text/plain; charset=utf-8\r\nX-Device-Name: Pixel%209\r\nExpect: 100-continue\r\nContent-Length: \(textBody.utf8.count)\r\n\r\n"
        try writeAll(fd: fd100, data: Data(hdr.utf8))
        let interim = try readAvailable(fd: fd100)
        #expect(String(data: interim, encoding: .utf8)?.contains("100 Continue") == true)
        try writeAll(fd: fd100, data: Data(textBody.utf8))
        let finalResp = try readUntilEOF(fd: fd100)
        #expect(String(data: finalResp, encoding: .utf8)?.contains("200 OK") == true)

        try await waitUntil(timeout: 2.0) { env.collector.clips.count == 1 }
        if case .text(let receivedText, _, let device) = env.collector.clips[0] {
            #expect(receivedText == textBody)
            #expect(device == "Pixel 9")
        } else {
            Issue.record("Expected InboundClip.text")
        }

        // 4. File upload with percent-encoded UTF-8 filename
        let fileData = Data(repeating: 0x5A, count: 80_000)
        var uploadReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/clip")!)
        uploadReq.httpMethod = "POST"
        uploadReq.setValue("Bearer \(env.token)", forHTTPHeaderField: "Authorization")
        uploadReq.setValue("application/pdf", forHTTPHeaderField: "Content-Type")
        uploadReq.setValue("r%C3%A9sum%C3%A9%20final.pdf", forHTTPHeaderField: "X-Filename")
        uploadReq.setValue("Pixel%209", forHTTPHeaderField: "X-Device-Name")
        uploadReq.httpBody = fileData
        let (_, uploadResp) = try await URLSession.shared.data(for: uploadReq)
        #expect((uploadResp as? HTTPURLResponse)?.statusCode == 200)

        try await waitUntil(timeout: 2.0) { env.collector.clips.count == 2 }
        if case .file(let savedURL, let filename, _, let size, _) = env.collector.clips[1] {
            #expect(filename == "résumé final.pdf")
            #expect(size == UInt64(fileData.count))
            #expect(try Data(contentsOf: savedURL) == fileData)
        } else {
            Issue.record("Expected InboundClip.file")
        }

        // 5. Partial interrupted upload deletes .tmp-* immediately
        let fdAbort = try connectTCP(port: port)
        let abortHeader = "POST /clip HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(env.token)\r\nContent-Type: application/octet-stream\r\nX-Filename: broken.bin\r\nContent-Length: 10000\r\n\r\npartial"
        try writeAll(fd: fdAbort, data: Data(abortHeader.utf8))
        close(fdAbort)

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.contains { !$0.success } }
        let items = try FileManager.default.contentsOfDirectory(atPath: env.config.downloadsDirectory.path)
        #expect(!items.contains { $0.hasPrefix(".tmp-") || $0 == "broken.bin" })

        // 6. Image upload saves to downloadsDirectory with exact original filename AND emits .image
        let imgBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
        let originalImageName = "Théodore_Géricault_-_The_Raft.jpg"
        let encodedImageName = originalImageName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        var imgReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/clip")!)
        imgReq.httpMethod = "POST"
        imgReq.setValue("Bearer \(env.token)", forHTTPHeaderField: "Authorization")
        imgReq.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        imgReq.setValue(encodedImageName, forHTTPHeaderField: "X-Filename")
        imgReq.setValue("samsung%20SM-G998B", forHTTPHeaderField: "X-Device-Name")
        imgReq.httpBody = imgBytes
        let (_, imgResp) = try await URLSession.shared.data(for: imgReq)
        #expect((imgResp as? HTTPURLResponse)?.statusCode == 200)

        try await waitUntil(timeout: 2.0) { env.collector.clips.count == 3 }
        if case .image(let savedURL, let data, let mime, let filename, let device) = env.collector.clips[2] {
            #expect(filename == originalImageName)
            #expect(savedURL.lastPathComponent == originalImageName)
            #expect(savedURL.deletingLastPathComponent().path == env.config.downloadsDirectory.path)
            #expect(mime == "image/jpeg")
            #expect(device == "samsung SM-G998B")
            #expect(data == imgBytes)
            #expect(try Data(contentsOf: savedURL) == imgBytes)
        } else {
            Issue.record("Expected InboundClip.image")
        }

        // 7. HUD rounded mask image helper produces valid stretchable mask
        let mask = TransferHUDPanel.roundedMaskImage(cornerRadius: 14)
        #expect(mask.size.width == 29)
        #expect(mask.size.height == 29)
        #expect(mask.resizingMode == .stretch)
    }

    // MARK: - Test Socket Helpers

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

    private func connectTCP(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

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
        if n < 0 { throw POSIXError(.EIO) }
        return Data(buf[0..<n])
    }

    private func readUntilEOF(fd: Int32) throws -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    private func sendRawHTTP(port: UInt16, request: String) throws -> String {
        let fd = try connectTCP(port: port)
        defer { close(fd) }
        try writeAll(fd: fd, data: Data(request.utf8))
        let data = try readUntilEOF(fd: fd)
        return String(data: data, encoding: .utf8) ?? ""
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
