import XCTest
@testable import TailClipPhotoExplorer

final class PhotoCacheLRUTests: XCTestCase {
    func testCacheKeyAndStorage() {
        let manager = PhotoCacheManager.shared
        manager.setDeviceId("test_device")
        
        let key = manager.cacheKey(mediaId: 999, modifiedMs: 1700000000000)
        XCTAssertEqual(key, "999_1700000000000")
        
        // Store thumbnail
        let dummyJPEG = "testjpeg".data(using: .utf8)!
        manager.storeThumbnail(mediaId: 999, modifiedMs: 1700000000000, jpegData: dummyJPEG)
    }

    func testIndexSnapshotPersistence() {
        let manager = PhotoCacheManager.shared
        let deviceId = "snapshot_device"
        manager.setDeviceId(deviceId)

        let item = MediaItem(
            id: 1,
            kind: "image",
            name: "test.jpg",
            mime: "image/jpeg",
            size: 100,
            width: 100,
            height: 100,
            orientation: 0,
            durationMs: 0,
            takenMs: 1700000000000,
            modifiedMs: 1700000000000,
            bucketId: "b1",
            bucketName: "Camera"
        )

        manager.saveIndexSnapshot(deviceId: deviceId, items: [item])
        
        // Allow async save to complete
        Thread.sleep(forTimeInterval: 0.2)

        let loaded = manager.loadIndexSnapshot(deviceId: deviceId)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.count, 1)
        XCTAssertEqual(loaded?[0].id, 1)
        XCTAssertEqual(loaded?[0].name, "test.jpg")
    }
}
