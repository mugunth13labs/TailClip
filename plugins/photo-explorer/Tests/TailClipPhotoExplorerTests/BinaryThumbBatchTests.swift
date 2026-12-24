import XCTest
@testable import TailClipPhotoExplorer

final class BinaryThumbBatchTests: XCTestCase {
    func testParseValidBatch() {
        var data = Data()
        // Record 1: mediaId=123, status=0 (ok), jpegLen=4, jpeg="TEST"
        let mediaId1: Int64 = 123
        data.append(contentsOf: withUnsafeBytes(of: mediaId1.bigEndian) { Data($0) })
        data.append(UInt8(0))
        let len1: UInt32 = 4
        data.append(contentsOf: withUnsafeBytes(of: len1.bigEndian) { Data($0) })
        data.append("TEST".data(using: .utf8)!)

        let records = ThumbBatchRecord.parseBatch(from: data)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].mediaId, 123)
        XCTAssertEqual(records[0].status, 0)
        XCTAssertEqual(records[0].jpegData, "TEST".data(using: .utf8))
    }

    func testParseTruncatedBuffer() {
        var data = Data()
        let mediaId1: Int64 = 456
        data.append(contentsOf: withUnsafeBytes(of: mediaId1.bigEndian) { Data($0) })
        data.append(UInt8(0))
        let len1: UInt32 = 100 // Claims 100 bytes but we provide none
        data.append(contentsOf: withUnsafeBytes(of: len1.bigEndian) { Data($0) })

        let records = ThumbBatchRecord.parseBatch(from: data)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].status, 2)
        XCTAssertNil(records[0].jpegData)
    }

    func testMultiRecordUnalignedParseBatch() {
        var data = Data()
        // Record 1: mediaId=789, status=0, jpegLen=5, jpeg="JPEG!" (5 bytes so record 2 starts at offset 18 unaligned)
        let mediaId1: Int64 = 789
        data.append(contentsOf: withUnsafeBytes(of: mediaId1.bigEndian) { Data($0) })
        data.append(UInt8(0))
        let len1: UInt32 = 5
        data.append(contentsOf: withUnsafeBytes(of: len1.bigEndian) { Data($0) })
        data.append("JPEG!".data(using: .utf8)!)

        let mediaId2: Int64 = 999
        data.append(contentsOf: withUnsafeBytes(of: mediaId2.bigEndian) { Data($0) })
        data.append(UInt8(1)) // missing
        let len2: UInt32 = 0
        data.append(contentsOf: withUnsafeBytes(of: len2.bigEndian) { Data($0) })

        let records = ThumbBatchRecord.parseBatch(from: data)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0].mediaId, 789)
        XCTAssertEqual(records[0].status, 0)
        XCTAssertEqual(records[0].jpegData, "JPEG!".data(using: .utf8))
        XCTAssertEqual(records[1].mediaId, 999)
        XCTAssertEqual(records[1].status, 1)
        XCTAssertNil(records[1].jpegData)
    }
}
