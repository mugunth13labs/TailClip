import CryptoKit
import Darwin
import AppKit
import Foundation
import Testing
@testable import TailClip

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
            .appendingPathComponent("tailclip-http-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let home = root.appendingPathComponent("home", isDirectory: true)
        let downloads = root.appendingPathComponent("downloads", isDirectory: true)

        let config = try TailClipConfig.load(environment: [
            "TAILCLIP_HOME": home.path,
            "TAILCLIP_DOWNLOADS": downloads.path,
            "TAILCLIP_BIND": "127.0.0.1",
            "TAILCLIP_PORT": "0"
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
        #expect(okJSON?["app"] as? String == "tailclip")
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
    func parseDeviceInfoWithPhotoServerAndSupportsPhotoExplorer() {
        let payload = Data(#"{"type":"device_info","free_bytes":5000000000,"capabilities":["clipboard","photo-explorer"],"photo_server":{"host":"100.64.0.99","port":51234,"access_mode":"full"}}"#.utf8)
        let parsed = HTTPWebSocketServer.parseDeviceInfoPayload(payload)
        #expect(parsed != nil)
        #expect(parsed?.freeBytes == 5000000000)
        #expect(parsed?.capabilities == ["clipboard", "photo-explorer"])
        #expect(parsed?.photoServer?.host == "100.64.0.99")
        #expect(parsed?.photoServer?.port == 51234)
        #expect(parsed?.photoServer?.accessMode == "full")

        let clientInfo = ConnectedClientInfo(
            id: UUID(),
            name: "Pixel 9",
            freeBytes: 5000000,
            capabilities: ["clipboard", "photo-explorer"],
            photoServer: parsed?.photoServer
        )
        #expect(clientInfo.supportsPhotoExplorer)

        let clientWithoutPhotoServer = ConnectedClientInfo(
            id: UUID(),
            name: "Pixel 8",
            freeBytes: 5000000,
            capabilities: ["clipboard", "photo-explorer"],
            photoServer: nil
        )
        #expect(!clientWithoutPhotoServer.supportsPhotoExplorer)

        let clientWithoutCap = ConnectedClientInfo(
            id: UUID(),
            name: "Pixel 7",
            freeBytes: 5000000,
            capabilities: ["clipboard"],
            photoServer: parsed?.photoServer
        )
        #expect(!clientWithoutCap.supportsPhotoExplorer)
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
    }

    @Test
    func multiFileBoundedConcurrencyAndSingleOutcome() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(fd) }
        try await waitUntil(timeout: 2.0) { env.server.connectedClients().count == 1 }
        let clientID = try #require(env.server.connectedClients().first?.id)

        var files: [HTTPWebSocketServer.QueuedOutboundFile] = []
        var expectedByFilename: [String: Data] = [:]
        for index in 1...5 {
            let name = "file\(index).bin"
            let url = env.root.appendingPathComponent(name)
            let data = Data(repeating: UInt8(index), count: 70_000 + index * 13)
            try data.write(to: url)
            expectedByFilename[name] = data
            files.append(HTTPWebSocketServer.QueuedOutboundFile(
                url: url,
                filename: name,
                mime: "application/octet-stream",
                size: UInt64(data.count)
            ))
        }

        let jobID = try #require(env.server.stageAndOfferFiles(files, targetSessionIDs: [clientID], maxConcurrent: 3))

        // Only 3 WS "file" offers should arrive initially
        var pendingOffers: [(filename: String, offerID: String)] = []
        for _ in 0..<3 {
            let frame = try readWSFrame(fd: fd)
            let json = try #require(JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
            #expect(json["type"] as? String == "file")
            pendingOffers.append((
                filename: try #require(json["filename"] as? String),
                offerID: try #require(json["id"] as? String)
            ))
        }
        #expect(pendingOffers.map(\.filename) == ["file1.bin", "file2.bin", "file3.bin"])
        #expect(try tryReadWSFrame(fd: fd, timeoutMs: 150) == nil)

        // Initial progress should reflect 0 done, 5 total, 3 active
        try await waitUntil(timeout: 2.0) { !env.collector.progress.isEmpty }
        let initialProgress = try #require(env.collector.progress.first)
        #expect(initialProgress.transferID == jobID)
        #expect(initialProgress.totalFiles == 5)
        #expect(initialProgress.completedFiles == 0)
        #expect(initialProgress.remainingFiles == 5)
        #expect(initialProgress.activeFiles.count == 3)

        // Download file 1 -> file 4 offer arrives immediately
        let first = pendingOffers.removeFirst()
        let (dl1Data, dl1Resp) = try await downloadOffer(port: port, token: env.token, offerID: first.offerID)
        #expect((dl1Resp as? HTTPURLResponse)?.statusCode == 200)
        #expect(dl1Data == expectedByFilename[first.filename])

        let frame4 = try readWSFrame(fd: fd)
        let json4 = try #require(JSONSerialization.jsonObject(with: frame4.payload) as? [String: Any])
        #expect(json4["type"] as? String == "file")
        #expect(json4["filename"] as? String == "file4.bin")
        pendingOffers.append((filename: "file4.bin", offerID: try #require(json4["id"] as? String)))
        #expect(try tryReadWSFrame(fd: fd, timeoutMs: 120) == nil)

        // Download remaining offers (2, 3, 4) -> file 5 arrives when slot frees
        var sawFile5 = false
        while !pendingOffers.isEmpty {
            let next = pendingOffers.removeFirst()
            let (dlData, dlResp) = try await downloadOffer(port: port, token: env.token, offerID: next.offerID)
            #expect((dlResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(dlData == expectedByFilename[next.filename])

            if !sawFile5, let extraFrame = try tryReadWSFrame(fd: fd, timeoutMs: 300) {
                let extraJSON = try #require(JSONSerialization.jsonObject(with: extraFrame.payload) as? [String: Any])
                #expect(extraJSON["type"] as? String == "file")
                #expect(extraJSON["filename"] as? String == "file5.bin")
                pendingOffers.append((filename: "file5.bin", offerID: try #require(extraJSON["id"] as? String)))
                sawFile5 = true
            }
        }
        #expect(sawFile5)

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.count == 1 }
        #expect(env.collector.outcomes.count == 1)
        let outcome = try #require(env.collector.outcomes.first)
        #expect(outcome.transferID == jobID)
        #expect(outcome.success)
        #expect(outcome.totalFiles == 5)
        #expect(outcome.succeededFiles == 5)
        #expect(outcome.failedItems.isEmpty)
        #expect(!outcome.cancelled)

        let jobProgressEvents = env.collector.progress.filter { $0.transferID == jobID }
        #expect(!jobProgressEvents.isEmpty)
        for progress in jobProgressEvents {
            #expect(progress.activeFiles.count <= 3)
            #expect(progress.completedFiles + progress.failedFiles + progress.remainingFiles == progress.totalFiles)
        }
        for file in files {
            #expect(FileManager.default.fileExists(atPath: file.url.path))
        }
    }

    @Test
    func multiFilePartialFailureContinuesRemainingAndReportsFailedItem() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(fd) }
        try await waitUntil(timeout: 2.0) { env.server.connectedClients().count == 1 }
        let clientID = try #require(env.server.connectedClients().first?.id)

        var files: [HTTPWebSocketServer.QueuedOutboundFile] = []
        var expectedByFilename: [String: Data] = [:]
        for index in 1...4 {
            let name = "part\(index).bin"
            let url = env.root.appendingPathComponent(name)
            let data = Data(repeating: UInt8(index + 10), count: 8_192)
            try data.write(to: url)
            expectedByFilename[name] = data
            files.append(HTTPWebSocketServer.QueuedOutboundFile(
                url: url,
                filename: name,
                mime: "application/octet-stream",
                size: UInt64(data.count)
            ))
        }

        let jobID = try #require(env.server.stageAndOfferFiles(files, targetSessionIDs: [clientID], maxConcurrent: 3))

        var offers: [(filename: String, offerID: String)] = []
        for _ in 0..<3 {
            let frame = try readWSFrame(fd: fd)
            let json = try #require(JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
            offers.append((
                filename: try #require(json["filename"] as? String),
                offerID: try #require(json["id"] as? String)
            ))
        }

        // Reject part2.bin with insufficient_space
        let rejectedOffer = offers.remove(at: 1)
        #expect(rejectedOffer.filename == "part2.bin")
        let rejectPayload = #"{"type":"transfer_rejected","id":"\#(rejectedOffer.offerID)","reason":"insufficient_space","available_bytes":1048576,"required_bytes":5242880}"#
        try sendWSFrame(fd: fd, opcode: 0x1, payload: Data(rejectPayload.utf8))

        // Slot refills with part4.bin
        let frame4 = try readWSFrame(fd: fd)
        let json4 = try #require(JSONSerialization.jsonObject(with: frame4.payload) as? [String: Any])
        #expect(json4["filename"] as? String == "part4.bin")
        offers.append((filename: "part4.bin", offerID: try #require(json4["id"] as? String)))

        // Download remaining 3 files
        for offer in offers {
            let (dlData, dlResp) = try await downloadOffer(port: port, token: env.token, offerID: offer.offerID)
            #expect((dlResp as? HTTPURLResponse)?.statusCode == 200)
            #expect(dlData == expectedByFilename[offer.filename])
        }

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.count == 1 }
        #expect(env.collector.outcomes.count == 1)
        let outcome = try #require(env.collector.outcomes.first)
        #expect(outcome.transferID == jobID)
        #expect(!outcome.success)
        #expect(!outcome.cancelled)
        #expect(outcome.totalFiles == 4)
        #expect(outcome.succeededFiles == 3)
        #expect(outcome.hasRetryableFailures)
        #expect(outcome.failedItems.count == 1)
        #expect(outcome.failedItems[0].url == files[1].url)
        #expect(outcome.failedItems[0].filename == "part2.bin")
        #expect(outcome.failedItems[0].reason.contains("Insufficient storage"))
    }

    @Test
    func multiFileCancelAllAbortsActiveAndPendingWithSingleOutcome() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(fd) }
        try await waitUntil(timeout: 2.0) { env.server.connectedClients().count == 1 }
        let clientID = try #require(env.server.connectedClients().first?.id)

        var files: [HTTPWebSocketServer.QueuedOutboundFile] = []
        for index in 1...5 {
            let name = "cancel\(index).bin"
            let url = env.root.appendingPathComponent(name)
            let data = Data(repeating: UInt8(index + 20), count: 131_072)
            try data.write(to: url)
            files.append(HTTPWebSocketServer.QueuedOutboundFile(
                url: url,
                filename: name,
                mime: "application/octet-stream",
                size: UInt64(data.count)
            ))
        }

        let jobID = try #require(env.server.stageAndOfferFiles(files, targetSessionIDs: [clientID], maxConcurrent: 3))

        var offers: [String] = []
        for _ in 0..<3 {
            let frame = try readWSFrame(fd: fd)
            let json = try #require(JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
            offers.append(try #require(json["id"] as? String))
        }

        // Finish file 1 (this refills slot with file 4; file 5 remains pending)
        let (_, dl1Resp) = try await downloadOffer(port: port, token: env.token, offerID: offers[0])
        #expect((dl1Resp as? HTTPURLResponse)?.statusCode == 200)
        _ = try readWSFrame(fd: fd) // file 4 offer
        try await waitUntil(timeout: 2.0) { env.collector.progress.contains { $0.transferID == jobID && $0.completedFiles == 1 } }

        // Open an active stream on file 2 without completing before cancelling
        let streamFD = try connectTCP(port: port)
        defer { close(streamFD) }
        let req2 = "GET /transfer/\(offers[1]) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(env.token)\r\n\r\n"
        try writeAll(fd: streamFD, data: Data(req2.utf8))
        _ = try readAvailable(fd: streamFD)

        env.server.cancelTransfer(id: jobID)

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.count == 1 }
        #expect(env.collector.outcomes.count == 1)
        let outcome = try #require(env.collector.outcomes.first)
        #expect(outcome.transferID == jobID)
        #expect(!outcome.success)
        #expect(outcome.cancelled)
        #expect(outcome.succeededFiles == 1)
        #expect(outcome.totalFiles == 5)
        #expect(outcome.message == "Cancelled (1 of 5 sent)")
        #expect(!outcome.hasRetryableFailures)

        // Pending file 5 must never be offered
        #expect(try tryReadWSFrame(fd: fd, timeoutMs: 150) == nil)

        // Active stream aborts and cancelled offer 3 returns 404
        _ = try readUntilEOF(fd: streamFD)
        let (_, resp3) = try await downloadOffer(port: port, token: env.token, offerID: offers[2])
        #expect((resp3 as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test
    func targetedSendTextDeliversOnlyToSelectedSession() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd1 = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(fd1) }
        let fd2 = try openWebSocket(port: port, token: env.token, deviceName: "Galaxy%20S25")
        defer { close(fd2) }

        try await waitUntil(timeout: 2.0) { env.server.connectedClients().count == 2 }
        let clients = env.server.connectedClients()
        let c1 = try #require(clients.first { $0.name == "Pixel 9" })

        let sha1 = String(repeating: "a", count: 64)
        let sentTargeted = env.server.sendText("only-pixel", sha256: sha1, targetSessionIDs: [c1.id])
        #expect(sentTargeted == 1)

        let frame1 = try readWSFrame(fd: fd1)
        let json1 = try #require(JSONSerialization.jsonObject(with: frame1.payload) as? [String: Any])
        #expect(json1["type"] as? String == "text")
        #expect(json1["text"] as? String == "only-pixel")
        #expect(try tryReadWSFrame(fd: fd2, timeoutMs: 150) == nil)

        let sha2 = String(repeating: "b", count: 64)
        let sentBroadcast = env.server.sendText("both-devices", sha256: sha2)
        #expect(sentBroadcast == 2)

        let b1 = try readWSFrame(fd: fd1)
        let b2 = try readWSFrame(fd: fd2)
        let bj1 = try #require(JSONSerialization.jsonObject(with: b1.payload) as? [String: Any])
        let bj2 = try #require(JSONSerialization.jsonObject(with: b2.payload) as? [String: Any])
        #expect(bj1["text"] as? String == "both-devices")
        #expect(bj2["text"] as? String == "both-devices")
    }

    @Test
    func multiFileAllNPartialTargetRejectionAdjustsTotalBytesTo100Percent() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd1 = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(fd1) }
        let fd2 = try openWebSocket(port: port, token: env.token, deviceName: "Galaxy%20S25")
        defer { close(fd2) }
        try await waitUntil(timeout: 2.0) { env.server.connectedClients().count == 2 }
        let clients = env.server.connectedClients()
        let targetIDs = Set(clients.map(\.id))

        var files: [HTTPWebSocketServer.QueuedOutboundFile] = []
        var expectedData: [String: Data] = [:]
        for index in 1...3 {
            let name = "alln-\(index).bin"
            let url = env.root.appendingPathComponent(name)
            let data = Data(repeating: UInt8(index + 40), count: 80_000)
            try data.write(to: url)
            expectedData[name] = data
            files.append(HTTPWebSocketServer.QueuedOutboundFile(
                url: url,
                filename: name,
                mime: "application/octet-stream",
                size: UInt64(data.count)
            ))
        }

        let jobID = try #require(env.server.stageAndOfferFiles(files, targetSessionIDs: targetIDs, maxConcurrent: 3))

        var pixelOffers: [(filename: String, offerID: String)] = []
        var galaxyOffers: [(filename: String, offerID: String)] = []
        for _ in 0..<3 {
            let j1 = try #require(JSONSerialization.jsonObject(with: try readWSFrame(fd: fd1).payload) as? [String: Any])
            let j2 = try #require(JSONSerialization.jsonObject(with: try readWSFrame(fd: fd2).payload) as? [String: Any])
            pixelOffers.append((try #require(j1["filename"] as? String), try #require(j1["id"] as? String)))
            galaxyOffers.append((try #require(j2["filename"] as? String), try #require(j2["id"] as? String)))
        }

        // Pixel 9 downloads file 1, Galaxy S25 rejects file 1
        let (d1, r1) = try await downloadOffer(port: port, token: env.token, offerID: pixelOffers[0].offerID)
        #expect((r1 as? HTTPURLResponse)?.statusCode == 200)
        #expect(d1 == expectedData[pixelOffers[0].filename])

        let rejectMsg = #"{"type":"transfer_rejected","id":"\#(galaxyOffers[0].offerID)","reason":"user_declined"}"#
        try sendWSFrame(fd: fd2, opcode: 0x1, payload: Data(rejectMsg.utf8))

        // Both devices download files 2 and 3 concurrently
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 1...2 {
                let pOffer = pixelOffers[idx]
                let gOffer = galaxyOffers[idx]
                group.addTask {
                    let (data, resp) = try await self.downloadOffer(port: port, token: env.token, offerID: pOffer.offerID)
                    #expect((resp as? HTTPURLResponse)?.statusCode == 200)
                    #expect(data == expectedData[pOffer.filename])
                }
                group.addTask {
                    let (data, resp) = try await self.downloadOffer(port: port, token: env.token, offerID: gOffer.offerID)
                    #expect((resp as? HTTPURLResponse)?.statusCode == 200)
                    #expect(data == expectedData[gOffer.filename])
                }
            }
            try await group.waitForAll()
        }

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.count == 1 }
        let outcome = try #require(env.collector.outcomes.first)
        #expect(outcome.transferID == jobID)
        #expect(!outcome.success)
        #expect(!outcome.cancelled)
        #expect(outcome.deviceName == "All (2)")
        #expect(outcome.totalFiles == 3)
        #expect(outcome.succeededFiles == 2)
        #expect(outcome.failedItems.count == 1)
        #expect(outcome.failedItems[0].filename == "alln-1.bin")
        #expect(outcome.failedItems[0].reason.contains("Galaxy S25"))
        #expect(outcome.hasRetryableFailures)

        // Final progress event before outcome should have reached 100% after totalBytes adjustment
        let finalProgress = try #require(env.collector.progress.filter { $0.transferID == jobID }.last)
        #expect(finalProgress.totalBytes > 0)
        #expect(finalProgress.bytesTransferred == finalProgress.totalBytes)
    }

    @Test
    func multiFileDisconnectMarksActiveAndPendingItemsFailedInSingleOutcome() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        var closed = false
        defer { if !closed { close(fd) } }
        try await waitUntil(timeout: 2.0) { env.server.connectedClients().count == 1 }
        let clientID = try #require(env.server.connectedClients().first?.id)

        var files: [HTTPWebSocketServer.QueuedOutboundFile] = []
        for index in 1...5 {
            let name = "drop\(index).bin"
            let url = env.root.appendingPathComponent(name)
            let data = Data(repeating: UInt8(index), count: 4096)
            try data.write(to: url)
            files.append(HTTPWebSocketServer.QueuedOutboundFile(
                url: url,
                filename: name,
                mime: "application/octet-stream",
                size: UInt64(data.count)
            ))
        }

        let jobID = try #require(env.server.stageAndOfferFiles(files, targetSessionIDs: [clientID], maxConcurrent: 3))
        for _ in 0..<3 {
            _ = try readWSFrame(fd: fd)
        }

        // Disconnect WebSocket before downloading any file
        close(fd)
        closed = true

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.count == 1 }
        #expect(env.collector.outcomes.count == 1)
        let outcome = try #require(env.collector.outcomes.first)
        #expect(outcome.transferID == jobID)
        #expect(!outcome.success)
        #expect(!outcome.cancelled)
        #expect(outcome.totalFiles == 5)
        #expect(outcome.succeededFiles == 0)
        #expect(outcome.failedItems.count == 5)
        #expect(outcome.failedItems.allSatisfy { $0.reason == "Device disconnected" && $0.url != nil })
        #expect(outcome.hasRetryableFailures)
    }

    @Test
    func multiFileConcurrentDownloadsAndRefill() async throws {
        let env = try makeEnv()
        defer {
            env.server.stop()
            try? FileManager.default.removeItem(at: env.root)
        }

        try await env.server.start()
        let port = env.server.actualPort

        let fd = try openWebSocket(port: port, token: env.token, deviceName: "Pixel%209")
        defer { close(fd) }
        try await waitUntil(timeout: 2.0) { env.server.connectedClients().count == 1 }
        let clientID = try #require(env.server.connectedClients().first?.id)

        var files: [HTTPWebSocketServer.QueuedOutboundFile] = []
        var expectedByName: [String: Data] = [:]
        for index in 1...6 {
            let name = "par\(index).bin"
            let url = env.root.appendingPathComponent(name)
            let data = Data((0..<(140_000 + index * 1024)).map { UInt8(($0 + index) & 0xFF) })
            try data.write(to: url)
            expectedByName[name] = data
            files.append(HTTPWebSocketServer.QueuedOutboundFile(
                url: url,
                filename: name,
                mime: "application/octet-stream",
                size: UInt64(data.count)
            ))
        }

        let jobID = try #require(env.server.stageAndOfferFiles(files, targetSessionIDs: [clientID], maxConcurrent: 3))

        // Drain offers as they arrive and download up to 3 in parallel
        var remainingToReceive = 6
        var downloadedCount = 0
        try await withThrowingTaskGroup(of: (String, Data, Int).self) { group in
            for _ in 0..<3 {
                let frame = try readWSFrame(fd: fd)
                let json = try #require(JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
                let name = try #require(json["filename"] as? String)
                let offerID = try #require(json["id"] as? String)
                remainingToReceive -= 1
                group.addTask {
                    let (data, resp) = try await self.downloadOffer(port: port, token: env.token, offerID: offerID)
                    return (name, data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
                }
            }

            while let (name, data, status) = try await group.next() {
                #expect(status == 200)
                #expect(data == expectedByName[name])
                downloadedCount += 1
                if remainingToReceive > 0 {
                    let frame = try readWSFrame(fd: fd)
                    let json = try #require(JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
                    let nextName = try #require(json["filename"] as? String)
                    let nextOfferID = try #require(json["id"] as? String)
                    remainingToReceive -= 1
                    group.addTask {
                        let (nextData, resp) = try await self.downloadOffer(port: port, token: env.token, offerID: nextOfferID)
                        return (nextName, nextData, (resp as? HTTPURLResponse)?.statusCode ?? 0)
                    }
                }
            }
        }
        #expect(downloadedCount == 6)

        try await waitUntil(timeout: 2.0) { env.collector.outcomes.count == 1 }
        let outcome = try #require(env.collector.outcomes.first)
        #expect(outcome.transferID == jobID)
        #expect(outcome.success)
        #expect(outcome.succeededFiles == 6)
        #expect(outcome.totalFiles == 6)
        let jobProgress = env.collector.progress.filter { $0.transferID == jobID }
        #expect(jobProgress.allSatisfy { $0.activeFiles.count <= 3 })
        #expect(jobProgress.last?.bytesTransferred == jobProgress.last?.totalBytes)
    }

    // MARK: - Test Socket Helpers

    private func downloadOffer(port: UInt16, token: String, offerID: String) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/transfer/\(offerID)")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await URLSession.shared.data(for: req)
    }

    private func tryReadWSFrame(fd: Int32, timeoutMs: Int32) throws -> (opcode: UInt8, payload: Data)? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, timeoutMs)
        if ready <= 0 {
            return nil
        }
        return try readWSFrame(fd: fd)
    }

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
