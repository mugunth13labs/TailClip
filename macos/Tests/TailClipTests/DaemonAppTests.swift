import Foundation
import Testing
@testable import TailClip

@Suite
struct DaemonAppTests {
    @Test
    func clipboardOutboundRouting() {
        let shortText = "First sentence. Second sentence. Third sentence."
        let shortSha = ClipboardMonitor.sha256Hex(Data(shortText.utf8))
        #expect(
            DaemonApp.outboundRoute(for: .text(shortText, sha256: shortSha))
                == .autoSendText(text: shortText, sha256: shortSha)
        )

        let sixSentences = "One. Two. Three. Four. Five. Six."
        let sixSha = ClipboardMonitor.sha256Hex(Data(sixSentences.utf8))
        #expect(
            DaemonApp.outboundRoute(for: .text(sixSentences, sha256: sixSha))
                == .confirm(HUDConfirmItem(content: .text(
                    text: sixSentences,
                    sha256: sixSha,
                    byteCount: UInt64(sixSentences.utf8.count),
                    sentenceCount: 6
                )))
        )

        let largeSingleSentence = String(repeating: "a", count: ClipboardMonitor.autoSendMaxTextBytes)
        let largeSha = ClipboardMonitor.sha256Hex(Data(largeSingleSentence.utf8))
        #expect(
            DaemonApp.outboundRoute(for: .text(largeSingleSentence, sha256: largeSha))
                == .confirm(HUDConfirmItem(content: .text(
                    text: largeSingleSentence,
                    sha256: largeSha,
                    byteCount: 4_096,
                    sentenceCount: 1
                )))
        )

        let stagedText = Data(repeating: 0x41, count: ClipboardMonitor.inlineTextLimitBytes)
        let stagedSha = ClipboardMonitor.sha256Hex(stagedText)
        #expect(
            DaemonApp.outboundRoute(for: .file(
                urls: [],
                stagedData: stagedText,
                filename: "clipboard.txt",
                mime: "text/plain; charset=utf-8",
                size: UInt64(stagedText.count),
                sha256: stagedSha
            ))
                == .confirm(HUDConfirmItem(content: .file(
                    urls: [],
                    stagedData: stagedText,
                    filename: "clipboard.txt",
                    mime: "text/plain; charset=utf-8",
                    size: UInt64(stagedText.count)
                )))
        )
    }

    @Test
    func retryTargetSessionResolution() {
        let pixelOriginalID = UUID()
        let galaxyOriginalID = UUID()
        let pixelReconnectedID = UUID()

        let survivingPixel = ConnectedClientInfo(id: pixelOriginalID, name: "Pixel 9")
        let galaxy = ConnectedClientInfo(id: galaxyOriginalID, name: "Galaxy S25")
        let reconnectedPixel = ConnectedClientInfo(id: pixelReconnectedID, name: "Pixel 9")

        // 1. Surviving session UUIDs are matched directly
        let outcomeWithSurviving = TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "a.bin",
            deviceName: "Pixel 9",
            success: false,
            message: "Failed",
            targetSessionIDs: [pixelOriginalID, UUID()]
        )
        #expect(
            DaemonApp.resolveRetryTargetSessionIDs(
                outcome: outcomeWithSurviving,
                connectedClients: [survivingPixel, galaxy]
            ) == [pixelOriginalID]
        )

        // 2. "All (" fallback selects all connected clients when original UUIDs are gone
        let allOutcome = TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "a.bin",
            deviceName: "All (2)",
            success: false,
            message: "Failed",
            targetSessionIDs: [UUID(), UUID()]
        )
        #expect(
            DaemonApp.resolveRetryTargetSessionIDs(
                outcome: allOutcome,
                connectedClients: [reconnectedPixel, galaxy]
            ) == [pixelReconnectedID, galaxyOriginalID]
        )

        // 3. Reconnected single device with new UUID resolves by matching deviceName
        let singleOutcome = TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "a.bin",
            deviceName: "Pixel 9",
            success: false,
            message: "Failed",
            targetSessionIDs: [pixelOriginalID]
        )
        #expect(
            DaemonApp.resolveRetryTargetSessionIDs(
                outcome: singleOutcome,
                connectedClients: [reconnectedPixel, galaxy]
            ) == [pixelReconnectedID]
        )

        // 4. Disconnected device with no matching name returns empty
        #expect(
            DaemonApp.resolveRetryTargetSessionIDs(
                outcome: singleOutcome,
                connectedClients: [galaxy]
            ).isEmpty
        )
        #expect(
            DaemonApp.resolveRetryTargetSessionIDs(
                outcome: allOutcome,
                connectedClients: []
            ).isEmpty
        )

        // 5. Image and multi-URL file payloads route to confirm
        let imgData = Data([0x89, 0x50, 0x4E, 0x47])
        let imgSha = ClipboardMonitor.sha256Hex(imgData)
        #expect(
            DaemonApp.outboundRoute(for: .image(data: imgData, mime: "image/png", filename: "shot.png", sha256: imgSha))
                == .confirm(HUDConfirmItem(content: .image(data: imgData, filename: "shot.png", mime: "image/png")))
        )

        let urls = [URL(fileURLWithPath: "/tmp/one.bin"), URL(fileURLWithPath: "/tmp/two.bin")]
        #expect(
            DaemonApp.outboundRoute(for: .file(
                urls: urls,
                stagedData: nil,
                filename: "one.bin",
                mime: "application/octet-stream",
                size: 2048,
                sha256: String(repeating: "c", count: 64)
            ))
                == .confirm(HUDConfirmItem(content: .file(
                    urls: urls,
                    stagedData: nil,
                    filename: "one.bin",
                    mime: "application/octet-stream",
                    size: 2048
                )))
        )

        // 6. 262143-byte single-sentence text routes to .confirm(.text)
        let almost256KB = String(repeating: "x", count: ClipboardMonitor.inlineTextLimitBytes - 1)
        let almostSha = ClipboardMonitor.sha256Hex(Data(almost256KB.utf8))
        #expect(
            DaemonApp.outboundRoute(for: .text(almost256KB, sha256: almostSha))
                == .confirm(HUDConfirmItem(content: .text(
                    text: almost256KB,
                    sha256: almostSha,
                    byteCount: UInt64(ClipboardMonitor.inlineTextLimitBytes - 1),
                    sentenceCount: 1
                )))
        )
    }
}
