import Foundation

public struct MediaItem: Codable, Identifiable, Hashable {
    public let id: Int64
    public let kind: String // "image" | "video"
    public let name: String
    public let mime: String
    public let size: Int64
    public let width: Int
    public let height: Int
    public let orientation: Int
    public let durationMs: Int64
    public let takenMs: Int64
    public let modifiedMs: Int64
    public let bucketId: String
    public let bucketName: String

    public enum CodingKeys: String, CodingKey {
        case id
        case kind
        case name
        case mime
        case size
        case width
        case height
        case orientation
        case durationMs = "duration_ms"
        case takenMs = "taken_ms"
        case modifiedMs = "modified_ms"
        case bucketId = "bucket_id"
        case bucketName = "bucket_name"
    }

    public init(id: Int64, kind: String, name: String, mime: String, size: Int64, width: Int, height: Int, orientation: Int, durationMs: Int64, takenMs: Int64, modifiedMs: Int64, bucketId: String, bucketName: String) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mime = mime
        self.size = size
        self.width = width
        self.height = height
        self.orientation = orientation
        self.durationMs = durationMs
        self.takenMs = takenMs
        self.modifiedMs = modifiedMs
        self.bucketId = bucketId
        self.bucketName = bucketName
    }

    public var isVideo: Bool { kind == "video" }
    public var effectiveDateMs: Int64 { takenMs > 0 ? takenMs : modifiedMs }
    public var filename: String { name }
}

public struct AlbumInfo: Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let count: Int
    public let coverId: Int64?
    public let latestMs: Int64?

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case count
        case coverId = "cover_id"
        case latestMs = "latest_ms"
    }

    public init(id: String, name: String, count: Int, coverId: Int64? = nil, latestMs: Int64? = nil) {
        self.id = id
        self.name = name
        self.count = count
        self.coverId = coverId
        self.latestMs = latestMs
    }
}

public struct AlbumsResponse: Codable {
    public let accessMode: String
    public let totalCount: Int
    public let videosCount: Int
    public let albums: [AlbumInfo]

    public enum CodingKeys: String, CodingKey {
        case accessMode = "access_mode"
        case totalCount = "total_count"
        case videosCount = "videos_count"
        case albums
    }

    public init(accessMode: String, totalCount: Int, videosCount: Int, albums: [AlbumInfo]) {
        self.accessMode = accessMode
        self.totalCount = totalCount
        self.videosCount = videosCount
        self.albums = albums
    }
}

public struct ConnectedPhotoDevice: Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int
    public let accessMode: String

    public init(id: String, name: String, host: String, port: Int, accessMode: String) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.accessMode = accessMode
    }
}

public struct ThumbBatchRecord {
    public let mediaId: Int64
    public let status: UInt8 // 0=ok, 1=missing, 2=err
    public let jpegData: Data?

    public init(mediaId: Int64, status: UInt8, jpegData: Data?) {
        self.mediaId = mediaId
        self.status = status
        self.jpegData = jpegData
    }

    public static func parseBatch(from data: Data) -> [ThumbBatchRecord] {
        var results: [ThumbBatchRecord] = []
        let bytes = [UInt8](data)
        var offset = 0
        
        while offset + 13 <= bytes.count {
            // media_id: 8 bytes BE Int64
            var u64: UInt64 = 0
            for i in 0..<8 {
                u64 = (u64 << 8) | UInt64(bytes[offset + i])
            }
            let mediaId = Int64(bitPattern: u64)
            offset += 8
            
            // status: 1 byte
            let status = bytes[offset]
            offset += 1
            
            // jpeg_len: 4 bytes BE UInt32
            var u32: UInt32 = 0
            for i in 0..<4 {
                u32 = (u32 << 8) | UInt32(bytes[offset + i])
            }
            let jpegLen = u32
            offset += 4
            
            if offset + Int(jpegLen) <= bytes.count {
                let jpegSubdata = data.subdata(in: offset..<offset+Int(jpegLen))
                results.append(ThumbBatchRecord(mediaId: mediaId, status: status, jpegData: status == 0 ? jpegSubdata : nil))
                offset += Int(jpegLen)
            } else {
                // Truncated buffer
                results.append(ThumbBatchRecord(mediaId: mediaId, status: 2, jpegData: nil))
                break
            }
        }
        return results
    }
}
