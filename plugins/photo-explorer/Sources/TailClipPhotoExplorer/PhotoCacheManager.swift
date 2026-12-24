import Foundation
import AppKit
import ImageIO

public class PhotoCacheManager {
    public static let shared = PhotoCacheManager()

    private let memoryCache = NSCache<NSString, CGImage>()
    private let fileManager = FileManager.default
    private var tailclipHome: URL
    private var currentDeviceId: String = ""

    private let queue = DispatchQueue(label: "com.tailclip.photocache", qos: .utility)
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    public init() {
        let homeStr = ProcessInfo.processInfo.environment["TAILCLIP_HOME"] ?? NSHomeDirectory()
        self.tailclipHome = URL(fileURLWithPath: homeStr)
        
        memoryCache.totalCostLimit = 64 * 1024 * 1024 // 64 MB
        setupMemoryPressureListener()
    }

    public func setDeviceId(_ deviceId: String) {
        self.currentDeviceId = deviceId
        ensureDirectories()
    }

    private func ensureDirectories() {
        guard !currentDeviceId.isEmpty else { return }
        let thumbsDir = tailclipHome.appendingPathComponent("cache/photo-explorer/\(currentDeviceId)/thumbs", isDirectory: true)
        try? fileManager.createDirectory(at: thumbsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    public func cacheKey(mediaId: Int64, modifiedMs: Int64) -> String {
        return "\(mediaId)_\(modifiedMs)"
    }

    public func getCachedImage(mediaId: Int64, modifiedMs: Int64) -> CGImage? {
        let key = cacheKey(mediaId: mediaId, modifiedMs: modifiedMs) as NSString
        if let cached = memoryCache.object(forKey: key) {
            return cached
        }
        
        // Check disk
        let fileURL = diskFileURL(mediaId: mediaId, modifiedMs: modifiedMs)
        if fileManager.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL),
           let cgImage = decodeThumbnail(from: data) {
            let cost = cgImage.bytesPerRow * cgImage.height
            memoryCache.setObject(cgImage, forKey: key, cost: cost)
            return cgImage
        }
        return nil
    }

    public func storeThumbnail(mediaId: Int64, modifiedMs: Int64, jpegData: Data) {
        let key = cacheKey(mediaId: mediaId, modifiedMs: modifiedMs) as NSString
        if let cgImage = decodeThumbnail(from: jpegData) {
            let cost = cgImage.bytesPerRow * cgImage.height
            memoryCache.setObject(cgImage, forKey: key, cost: cost)
        }
        
        queue.async { [weak self] in
            guard let self = self, !self.currentDeviceId.isEmpty else { return }
            let fileURL = self.diskFileURL(mediaId: mediaId, modifiedMs: modifiedMs)
            try? jpegData.write(to: fileURL, options: [.atomic])
            try? self.fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            self.enforceDiskCacheCap()
        }
    }

    public func saveIndexSnapshot(deviceId: String, items: [MediaItem]) {
        queue.async { [weak self] in
            guard let self = self, !deviceId.isEmpty else { return }
            let dir = self.tailclipHome.appendingPathComponent("cache/photo-explorer/\(deviceId)", isDirectory: true)
            try? self.fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fileURL = dir.appendingPathComponent("index.json")
            if let data = try? JSONEncoder().encode(items) {
                try? data.write(to: fileURL, options: [.atomic])
                try? self.fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        }
    }

    public func loadIndexSnapshot(deviceId: String) -> [MediaItem]? {
        guard !deviceId.isEmpty else { return nil }
        let fileURL = tailclipHome.appendingPathComponent("cache/photo-explorer/\(deviceId)/index.json")
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let items = try? JSONDecoder().decode([MediaItem].self, from: data) else {
            return nil
        }
        return items
    }

    public func purgeMemoryCache() {
        memoryCache.removeAllObjects()
    }

    public func clearAllDiskCache() {
        let rootCache = tailclipHome.appendingPathComponent("cache/photo-explorer", isDirectory: true)
        try? fileManager.removeItem(at: rootCache)
        purgeMemoryCache()
    }

    private func diskFileURL(mediaId: Int64, modifiedMs: Int64) -> URL {
        let thumbsDir = tailclipHome.appendingPathComponent("cache/photo-explorer/\(currentDeviceId)/thumbs", isDirectory: true)
        return thumbsDir.appendingPathComponent("\(mediaId)_\(modifiedMs).jpg")
    }

    private func decodeThumbnail(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func setupMemoryPressureListener() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        source.setEventHandler { [weak self] in
            self?.memoryCache.removeAllObjects()
        }
        source.resume()
        self.memoryPressureSource = source
    }

    private func enforceDiskCacheCap() {
        let rootCache = tailclipHome.appendingPathComponent("cache/photo-explorer", isDirectory: true)
        guard let enumerator = fileManager.enumerator(at: rootCache, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }

        var files: [(url: URL, size: Int64, date: Date)] = []
        var totalSize: Int64 = 0

        for case let fileURL as URL in enumerator {
            guard let resourceValues = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = resourceValues.fileSize,
                  let date = resourceValues.contentModificationDate else { continue }
            files.append((fileURL, Int64(size), date))
            totalSize += Int64(size)
        }

        // 500 MB cap
        let maxCap: Int64 = 500 * 1024 * 1024
        if totalSize > maxCap {
            // Sort oldest first
            files.sort { $0.date < $1.date }
            for file in files {
                if totalSize <= maxCap { break }
                try? fileManager.removeItem(at: file.url)
                totalSize -= file.size
            }
        }
    }
}
