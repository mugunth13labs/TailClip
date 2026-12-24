import XCTest
@testable import TailClipPhotoExplorer

final class DateGroupingAndDeltaSyncTests: XCTestCase {
    func testMediaItemDecoding() {
        let json = """
        {
            "id": 1,
            "kind": "image",
            "name": "IMG_0001.jpg",
            "mime": "image/jpeg",
            "size": 204800,
            "width": 1920,
            "height": 1080,
            "orientation": 0,
            "duration_ms": 0,
            "taken_ms": 1700000000000,
            "modified_ms": 1700000000000,
            "bucket_id": "bucket_1",
            "bucket_name": "Camera"
        }
        """.data(using: .utf8)!

        let item = try? JSONDecoder().decode(MediaItem.self, from: json)
        XCTAssertNotNil(item)
        XCTAssertEqual(item?.id, 1)
        XCTAssertEqual(item?.filename, "IMG_0001.jpg")
        XCTAssertFalse(item!.isVideo)
        XCTAssertEqual(item?.effectiveDateMs, 1700000000000)
    }

    func testAlbumInfoAndResponseDecoding() {
        let json = """
        {
            "access_mode": "full",
            "total_count": 10,
            "videos_count": 2,
            "albums": [
                {
                    "id": "bucket_1",
                    "name": "Camera",
                    "count": 8,
                    "cover_id": 1,
                    "latest_ms": 1700000000000
                }
            ]
        }
        """.data(using: .utf8)!

        let response = try? JSONDecoder().decode(AlbumsResponse.self, from: json)
        XCTAssertNotNil(response)
        XCTAssertEqual(response?.accessMode, "full")
        XCTAssertEqual(response?.totalCount, 10)
        XCTAssertEqual(response?.videosCount, 2)
        XCTAssertEqual(response?.albums.count, 1)
        XCTAssertEqual(response?.albums[0].name, "Camera")
        XCTAssertEqual(response?.albums[0].coverId, 1)
    }
}
