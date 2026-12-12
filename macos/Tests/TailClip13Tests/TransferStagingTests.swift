import Foundation
import Testing
@testable import TailClip13

@Suite
struct TransferStagingTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailclip13-staging-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test
    func multiDeviceAllNRetentionAndCleanup() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tempFile = tempDir.appendingPathComponent("staged.bin")
        try Data("hello-all-n".utf8).write(to: tempFile)

        let staging = TransferStaging(ttlSeconds: 120)
        let s1 = UUID()
        let s2 = UUID()
        let s3 = UUID()

        let batch = staging.stage(
            kind: .file,
            payload: .file(url: tempFile, filename: "staged.bin", mime: "application/octet-stream", size: 11, deleteAfterCompletion: true),
            targetSessionIDs: [s1, s2, s3]
        )

        #expect(staging.activeBatchCount() == 1)
        #expect(batch.offersBySession.count == 3)

        let offer1 = try #require(batch.offersBySession[s1])
        let offer2 = try #require(batch.offersBySession[s2])
        let offer3 = try #require(batch.offersBySession[s3])

        // First device downloads and finishes -> payload MUST stay pinned for s2 & s3
        #expect(staging.resolveOffer(offerID: offer1) != nil)
        staging.markDownloadStarted(offerID: offer1)
        staging.markDownloadFinished(offerID: offer1)

        #expect(staging.activeBatchCount() == 1)
        #expect(FileManager.default.fileExists(atPath: tempFile.path))
        #expect(staging.resolveOffer(offerID: offer1) == nil)
        #expect(staging.resolveOffer(offerID: offer2) != nil)

        // Second device rejects -> does NOT abort s3
        let rejected = staging.markRejected(offerID: offer2)
        #expect(rejected?.batchID == batch.batchID)
        #expect(rejected?.sessionID == s2)
        #expect(staging.activeBatchCount() == 1)
        #expect(FileManager.default.fileExists(atPath: tempFile.path))
        #expect(staging.resolveOffer(offerID: offer3) != nil)

        // Third device starts downloading, then its WS drops mid-download -> MUST stay pinned while activeDownloads > 0
        staging.markDownloadStarted(offerID: offer3)
        staging.removeSession(s3)
        #expect(staging.activeBatchCount() == 1)
        #expect(FileManager.default.fileExists(atPath: tempFile.path))

        // Finishing third device's HTTP download cleans up batch and temp file
        staging.markDownloadFinished(offerID: offer3)
        #expect(staging.activeBatchCount() == 0)
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
    }

    @Test
    func ttlSweepSkipsActiveDownloadsAndCleansIdle() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tempFile = tempDir.appendingPathComponent("ttl.bin")
        try Data("ttl".utf8).write(to: tempFile)

        let staging = TransferStaging(ttlSeconds: 10)
        let s1 = UUID()
        let batch = staging.stage(
            kind: .file,
            payload: .file(url: tempFile, filename: "ttl.bin", mime: "application/octet-stream", size: 3, deleteAfterCompletion: true),
            targetSessionIDs: [s1]
        )
        let offer1 = try #require(batch.offersBySession[s1])

        // Active download pins against TTL sweep
        staging.markDownloadStarted(offerID: offer1)
        let sweptWhileActive = staging.sweepExpired(now: Date().addingTimeInterval(60))
        #expect(sweptWhileActive.isEmpty)
        #expect(staging.activeBatchCount() == 1)
        #expect(FileManager.default.fileExists(atPath: tempFile.path))

        // Finish download -> already cleaned up since pendingSessionIDs empty
        staging.markDownloadFinished(offerID: offer1)
        #expect(staging.activeBatchCount() == 0)

        // Stage an idle batch and verify TTL sweep removes it
        let tempFile2 = tempDir.appendingPathComponent("ttl2.bin")
        try Data("ttl2".utf8).write(to: tempFile2)
        let batch2 = staging.stage(
            kind: .file,
            payload: .file(url: tempFile2, filename: "ttl2.bin", mime: "application/octet-stream", size: 4, deleteAfterCompletion: true),
            targetSessionIDs: [UUID()]
        )
        let sweptIdle = staging.sweepExpired(now: Date().addingTimeInterval(20))
        #expect(sweptIdle == [batch2.batchID])
        #expect(staging.activeBatchCount() == 0)
        #expect(!FileManager.default.fileExists(atPath: tempFile2.path))
    }
}
