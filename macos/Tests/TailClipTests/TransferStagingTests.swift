import Foundation
import Testing
@testable import TailClip

@Suite
struct TransferStagingTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailclip-staging-tests-\(UUID().uuidString)", isDirectory: true)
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

    @Test
    func transferModelDefaultsAndRetryableFlags() {
        let id = UUID()
        let defaultProgress = TransferProgress(
            transferID: id,
            direction: .upload,
            filename: "photo.png",
            deviceName: "Pixel 9",
            bytesTransferred: 512,
            totalBytes: 1024
        )
        #expect(defaultProgress.totalFiles == 1)
        #expect(defaultProgress.completedFiles == 0)
        #expect(defaultProgress.failedFiles == 0)
        #expect(defaultProgress.activeFiles.isEmpty)
        #expect(defaultProgress.remainingFiles == 1)

        let multiProgress = TransferProgress(
            transferID: id,
            direction: .upload,
            filename: "a.png + 4 more",
            deviceName: "Pixel 9",
            bytesTransferred: 2048,
            totalBytes: 5120,
            totalFiles: 5,
            completedFiles: 2,
            failedFiles: 1,
            activeFiles: [ActiveFileProgress(id: UUID(), filename: "d.png", bytesTransferred: 100, totalBytes: 1024)]
        )
        #expect(multiProgress.remainingFiles == 2)
        #expect(multiProgress.activeFiles.count == 1)

        let clampedProgress = TransferProgress(
            transferID: id,
            direction: .download,
            filename: "b.png",
            deviceName: "Pixel 9",
            bytesTransferred: 100,
            totalBytes: 100,
            totalFiles: 3,
            completedFiles: 2,
            failedFiles: 3
        )
        #expect(clampedProgress.remainingFiles == 0)

        let successOutcome = TransferOutcome(
            transferID: id,
            direction: .upload,
            filename: "photo.png",
            deviceName: "Pixel 9",
            success: true,
            message: "Sent"
        )
        #expect(successOutcome.totalFiles == 1)
        #expect(successOutcome.succeededFiles == 1)
        #expect(successOutcome.failedItems.isEmpty)
        #expect(successOutcome.targetSessionIDs.isEmpty)
        #expect(!successOutcome.cancelled)
        #expect(!successOutcome.hasRetryableFailures)

        let defaultFailureOutcome = TransferOutcome(
            transferID: id,
            direction: .upload,
            filename: "photo.png",
            deviceName: "Pixel 9",
            success: false,
            message: "Failed"
        )
        #expect(defaultFailureOutcome.succeededFiles == 0)
        #expect(!defaultFailureOutcome.hasRetryableFailures)

        let nonRetryableOnly = TransferOutcome(
            transferID: id,
            direction: .upload,
            filename: "photo.png",
            deviceName: "Pixel 9",
            success: false,
            message: "Failed",
            totalFiles: 2,
            succeededFiles: 1,
            failedItems: [FailedTransferItem(url: nil, filename: "clipboard.txt", reason: "Rejected")],
            targetSessionIDs: [UUID()],
            cancelled: false
        )
        #expect(!nonRetryableOnly.hasRetryableFailures)

        let retryableURL = URL(fileURLWithPath: "/tmp/retryable.bin")
        let retryableOutcome = TransferOutcome(
            transferID: id,
            direction: .upload,
            filename: "a.bin + 1 more",
            deviceName: "Pixel 9",
            success: false,
            message: "Sent 1 of 2 files (1 failed)",
            totalFiles: 2,
            succeededFiles: 1,
            failedItems: [
                FailedTransferItem(url: nil, filename: "mem.bin", reason: "Failed"),
                FailedTransferItem(url: retryableURL, filename: "retryable.bin", reason: "Insufficient storage")
            ],
            targetSessionIDs: [UUID()],
            cancelled: false
        )
        #expect(retryableOutcome.hasRetryableFailures)

        let cancelledWithURL = TransferOutcome(
            transferID: id,
            direction: .upload,
            filename: "a.bin + 1 more",
            deviceName: "Pixel 9",
            success: false,
            message: "Cancelled",
            totalFiles: 2,
            succeededFiles: 0,
            failedItems: [FailedTransferItem(url: retryableURL, filename: "retryable.bin", reason: "Cancelled")],
            targetSessionIDs: [UUID()],
            cancelled: true
        )
        #expect(!cancelledWithURL.hasRetryableFailures)
    }

    @Test
    func ttlSweepPreservesNonDeleteFilesAndSkipsActiveInMultiBatch() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let activeFile = tempDir.appendingPathComponent("active.bin")
        let idleFile = tempDir.appendingPathComponent("idle.bin")
        try Data("active".utf8).write(to: activeFile)
        try Data("idle".utf8).write(to: idleFile)

        let staging = TransferStaging(ttlSeconds: 10)
        let s1 = UUID()
        let activeBatch = staging.stage(
            kind: .file,
            payload: .file(url: activeFile, filename: "active.bin", mime: "application/octet-stream", size: 6, deleteAfterCompletion: false),
            targetSessionIDs: [s1]
        )
        let idleBatch = staging.stage(
            kind: .file,
            payload: .file(url: idleFile, filename: "idle.bin", mime: "application/octet-stream", size: 4, deleteAfterCompletion: false),
            targetSessionIDs: [s1]
        )

        let activeOffer = try #require(activeBatch.offersBySession[s1])
        staging.markDownloadStarted(offerID: activeOffer)

        let swept = staging.sweepExpired(now: Date().addingTimeInterval(15))
        #expect(swept == [idleBatch.batchID])
        #expect(staging.activeBatchCount() == 1)
        // Original user files (deleteAfterCompletion: false) must remain on disk
        #expect(FileManager.default.fileExists(atPath: activeFile.path))
        #expect(FileManager.default.fileExists(atPath: idleFile.path))

        staging.markDownloadFinished(offerID: activeOffer)
        #expect(staging.activeBatchCount() == 0)
        #expect(FileManager.default.fileExists(atPath: activeFile.path))
    }
}
