import AppKit
import CryptoKit
import Foundation
import UniformTypeIdentifiers

protocol PasteboardProvider: AnyObject {
    var changeCount: Int { get }
    var availableTypes: [NSPasteboard.PasteboardType] { get }
    func string(forType type: NSPasteboard.PasteboardType) -> String?
    func data(forType type: NSPasteboard.PasteboardType) -> Data?
    func fileURLs() -> [URL]
    func clearAndSetString(_ string: String)
    func clearAndSetImageData(_ data: Data, type: NSPasteboard.PasteboardType)
    func clearAndSetFileURL(_ url: URL)
}

final class SystemPasteboardProvider: PasteboardProvider {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int {
        pasteboard.changeCount
    }

    var availableTypes: [NSPasteboard.PasteboardType] {
        pasteboard.types ?? []
    }

    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        pasteboard.string(forType: type)
    }

    func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        pasteboard.data(forType: type)
    }

    func fileURLs() -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter { $0.isFileURL }
    }

    func clearAndSetString(_ string: String) {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    func clearAndSetImageData(_ data: Data, type: NSPasteboard.PasteboardType) {
        pasteboard.clearContents()
        pasteboard.setData(data, forType: type)
    }

    func clearAndSetFileURL(_ url: URL) {
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
    }
}

final class MockPasteboardProvider: PasteboardProvider {
    private let lock = NSLock()
    private var _changeCount: Int = 0
    private var _availableTypes: [NSPasteboard.PasteboardType] = []
    private var _strings: [NSPasteboard.PasteboardType: String] = [:]
    private var _data: [NSPasteboard.PasteboardType: Data] = [:]
    private var _fileURLs: [URL] = []

    var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _changeCount
    }

    var availableTypes: [NSPasteboard.PasteboardType] {
        lock.lock()
        defer { lock.unlock() }
        return _availableTypes
    }

    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return _strings[type]
    }

    func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return _data[type]
    }

    func fileURLs() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _fileURLs
    }

    func clearAndSetString(_ string: String) {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
        _availableTypes = [.string]
        _strings = [.string: string]
        _data = [:]
        _fileURLs = []
    }

    func clearAndSetImageData(_ data: Data, type: NSPasteboard.PasteboardType) {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
        _availableTypes = [type]
        _strings = [:]
        _data = [type: data]
        _fileURLs = []
    }

    func clearAndSetFileURL(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
        _availableTypes = [.fileURL]
        _strings = [:]
        _data = [:]
        _fileURLs = [url]
    }

    func simulateCopyString(_ string: String, extraTypes: [NSPasteboard.PasteboardType] = []) {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
        _availableTypes = [.string] + extraTypes
        _strings = [.string: string]
        _data = [:]
        _fileURLs = []
    }

    func simulateCopyData(
        _ data: Data,
        type: NSPasteboard.PasteboardType,
        extraTypes: [NSPasteboard.PasteboardType] = []
    ) {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
        _availableTypes = [type] + extraTypes
        _strings = [:]
        _data = [type: data]
        _fileURLs = []
    }

    func simulateCopyFileURLs(_ urls: [URL], extraTypes: [NSPasteboard.PasteboardType] = []) {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
        _availableTypes = [.fileURL] + extraTypes
        _strings = [:]
        _data = [:]
        _fileURLs = urls
    }

    func simulateCopyCustom(
        types: [NSPasteboard.PasteboardType],
        strings: [NSPasteboard.PasteboardType: String] = [:],
        data: [NSPasteboard.PasteboardType: Data] = [:],
        fileURLs: [URL] = []
    ) {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
        _availableTypes = types
        _strings = strings
        _data = data
        _fileURLs = fileURLs
    }

    func bumpChangeCountWithoutChangingContent() {
        lock.lock()
        defer { lock.unlock() }
        _changeCount += 1
    }
}

enum ClipboardPayload: Equatable, Sendable {
    case text(String, sha256: String)
    case image(data: Data, mime: String, filename: String, sha256: String)
    case file(urls: [URL], stagedData: Data?, filename: String, mime: String, size: UInt64, sha256: String)
}

final class ClipboardMonitor: @unchecked Sendable {
    static let inlineTextLimitBytes = 262_144 // 256 KB
    static let autoSendMaxSentences = 5
    static let autoSendMaxTextBytes = 4_096

    private static let ignoredExactTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
        "com.lastpass",
        "com.bitwarden",
        "org.keepassxc"
    ]

    private static let ignoredPrefixes: [String] = [
        "com.agilebits.onepassword",
        "com.lastpass",
        "com.bitwarden",
        "org.keepassxc"
    ]

    private let lock = NSLock()
    private let pasteboard: PasteboardProvider
    private let pollInterval: TimeInterval
    private var timer: DispatchSourceTimer?

    private var lastObservedChangeCount: Int
    private(set) var lastWrittenChangeCount: Int?
    private(set) var lastReceivedHash: String?
    private var _isPaused: Bool = false

    var onPayload: (@Sendable (ClipboardPayload) -> Void)?

    var isPaused: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isPaused
        }
        set {
            lock.lock()
            _isPaused = newValue
            lock.unlock()
        }
    }

    init(
        pasteboard: PasteboardProvider = SystemPasteboardProvider(),
        pollInterval: TimeInterval = 0.25,
        onPayload: (@Sendable (ClipboardPayload) -> Void)? = nil
    ) {
        self.pasteboard = pasteboard
        self.pollInterval = pollInterval
        self.onPayload = onPayload
        self.lastObservedChangeCount = pasteboard.changeCount
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        if timer != nil {
            lock.unlock()
            return
        }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        source.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    func stop() {
        lock.lock()
        let current = timer
        timer = nil
        lock.unlock()
        current?.cancel()
    }

    @discardableResult
    func pollOnce() -> ClipboardPayload? {
        let emitted: ClipboardPayload?
        let callback: (@Sendable (ClipboardPayload) -> Void)?

        lock.lock()
        let currentChangeCount = pasteboard.changeCount
        if currentChangeCount == lastObservedChangeCount {
            lock.unlock()
            return nil
        }
        lastObservedChangeCount = currentChangeCount

        if _isPaused {
            lock.unlock()
            return nil
        }

        if let writtenCount = lastWrittenChangeCount, currentChangeCount == writtenCount {
            lock.unlock()
            return nil
        }

        let types = pasteboard.availableTypes
        if Self.containsIgnoredType(types) {
            lock.unlock()
            return nil
        }

        guard let payload = extractPayload(types: types) else {
            lock.unlock()
            return nil
        }

        let hash = Self.payloadHash(for: payload)
        if let receivedHash = lastReceivedHash, receivedHash == hash {
            lastReceivedHash = nil
            lock.unlock()
            return nil
        }

        lastReceivedHash = nil
        emitted = payload
        callback = onPayload
        lock.unlock()

        if let emitted {
            callback?(emitted)
        }
        return emitted
    }

    func applyIncomingText(_ text: String, sha256: String) {
        let hash = sha256.isEmpty ? Self.sha256Hex(Data(text.utf8)) : sha256.lowercased()
        lock.lock()
        pasteboard.clearAndSetString(text)
        let count = pasteboard.changeCount
        lastWrittenChangeCount = count
        lastObservedChangeCount = count
        lastReceivedHash = hash
        lock.unlock()
    }

    func applyIncomingImage(_ data: Data, mime: String) {
        let hash = Self.sha256Hex(data)
        let pbType = Self.pasteboardType(forImageMime: mime)
        lock.lock()
        pasteboard.clearAndSetImageData(data, type: pbType)
        let count = pasteboard.changeCount
        lastWrittenChangeCount = count
        lastObservedChangeCount = count
        lastReceivedHash = hash
        lock.unlock()
    }

    func applyIncomingFileURL(_ url: URL) {
        let hash = Self.sha256Hex(Data(url.path.utf8))
        lock.lock()
        pasteboard.clearAndSetFileURL(url)
        let count = pasteboard.changeCount
        lastWrittenChangeCount = count
        lastObservedChangeCount = count
        lastReceivedHash = hash
        lock.unlock()
    }

    // MARK: - Helpers

    private func extractPayload(types: [NSPasteboard.PasteboardType]) -> ClipboardPayload? {
        // 1. Check Finder file URLs first (Finder also writes string/icon types alongside public.file-url)
        let urls = pasteboard.fileURLs()
        if !urls.isEmpty {
            let regularFiles = urls.filter { Self.isRegularFile($0) }
            if !regularFiles.isEmpty {
                let primary = regularFiles[0]
                let totalSize = regularFiles.reduce(UInt64(0)) { acc, url in
                    acc + (Self.fileSize(of: url) ?? 0)
                }
                let mime = regularFiles.count == 1 ? Self.mimeType(for: primary) : "application/octet-stream"
                let hashInput = regularFiles.map(\.path).joined(separator: "\n")
                let sha = Self.sha256Hex(Data(hashInput.utf8))
                return .file(
                    urls: regularFiles,
                    stagedData: nil,
                    filename: primary.lastPathComponent,
                    mime: mime,
                    size: totalSize,
                    sha256: sha
                )
            }
            return nil
        }

        // 2. Check images (PNG -> JPEG -> TIFF converted to PNG)
        let jpegType = NSPasteboard.PasteboardType("public.jpeg")
        if types.contains(.png), let pngData = pasteboard.data(forType: .png), !pngData.isEmpty {
            return .image(
                data: pngData,
                mime: "image/png",
                filename: Self.timestampedImageName(ext: "png"),
                sha256: Self.sha256Hex(pngData)
            )
        }
        if types.contains(jpegType), let jpegData = pasteboard.data(forType: jpegType), !jpegData.isEmpty {
            return .image(
                data: jpegData,
                mime: "image/jpeg",
                filename: Self.timestampedImageName(ext: "jpg"),
                sha256: Self.sha256Hex(jpegData)
            )
        }
        if types.contains(.tiff), let tiffData = pasteboard.data(forType: .tiff), !tiffData.isEmpty {
            if let rep = NSBitmapImageRep(data: tiffData),
               let pngData = rep.representation(using: .png, properties: [:]) {
                return .image(
                    data: pngData,
                    mime: "image/png",
                    filename: Self.timestampedImageName(ext: "png"),
                    sha256: Self.sha256Hex(pngData)
                )
            }
            return .image(
                data: tiffData,
                mime: "image/tiff",
                filename: Self.timestampedImageName(ext: "tiff"),
                sha256: Self.sha256Hex(tiffData)
            )
        }

        // 3. Check plain text
        let utf8Type = NSPasteboard.PasteboardType("public.utf8-plain-text")
        let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: utf8Type)
        if let text, !text.isEmpty {
            let utf8Data = Data(text.utf8)
            let sha = Self.sha256Hex(utf8Data)
            if utf8Data.count < Self.inlineTextLimitBytes {
                return .text(text, sha256: sha)
            } else {
                return .file(
                    urls: [],
                    stagedData: utf8Data,
                    filename: "clipboard.txt",
                    mime: "text/plain; charset=utf-8",
                    size: UInt64(utf8Data.count),
                    sha256: sha
                )
            }
        }

        return nil
    }

    static func sentenceCount(of text: String, limit: Int? = nil) -> Int {
        if let limit, limit <= 0 {
            return 0
        }
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.bySentences]) { substring, _, _, stop in
            guard let substring,
                  !substring.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            count += 1
            if let limit, count >= limit {
                stop = true
            }
        }
        return count
    }

    static func requiresConfirmationForText(_ text: String) -> Bool {
        if text.utf8.count >= autoSendMaxTextBytes {
            return true
        }
        return sentenceCount(of: text, limit: autoSendMaxSentences + 1) > autoSendMaxSentences
    }

    static func containsIgnoredType(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        for type in types {
            let raw = type.rawValue
            if ignoredExactTypes.contains(raw) {
                return true
            }
            for prefix in ignoredPrefixes where raw.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static let fallbackMimeTypes: [String: String] = [
        "pdf": "application/pdf",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "heic": "image/heic",
        "heif": "image/heif",
        "tif": "image/tiff",
        "tiff": "image/tiff",
        "svg": "image/svg+xml",
        "txt": "text/plain",
        "md": "text/markdown",
        "markdown": "text/markdown",
        "json": "application/json",
        "csv": "text/csv",
        "html": "text/html",
        "htm": "text/html",
        "xml": "application/xml",
        "rtf": "application/rtf",
        "zip": "application/zip",
        "tar": "application/x-tar",
        "gz": "application/gzip",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "m4v": "video/x-m4v",
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "m4a": "audio/mp4",
        "aac": "audio/aac",
        "doc": "application/msword",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    ]

    static func mimeType(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty {
            if let utType = UTType(filenameExtension: ext), let mime = utType.preferredMIMEType {
                return mime
            }
            if let fallback = fallbackMimeTypes[ext] {
                return fallback
            }
        }
        return "application/octet-stream"
    }

    private static func payloadHash(for payload: ClipboardPayload) -> String {
        switch payload {
        case .text(_, let sha256):
            return sha256
        case .image(_, _, _, let sha256):
            return sha256
        case .file(_, _, _, _, _, let sha256):
            return sha256
        }
    }

    private static func pasteboardType(forImageMime mime: String) -> NSPasteboard.PasteboardType {
        let lower = mime.lowercased()
        if lower.contains("png") {
            return .png
        }
        if lower.contains("jpeg") || lower.contains("jpg") {
            return NSPasteboard.PasteboardType("public.jpeg")
        }
        if lower.contains("tiff") {
            return .tiff
        }
        return .png
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return exists && !isDir.boolValue
    }

    private static func fileSize(of url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.uint64Value
    }

    private static func timestampedImageName(ext: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "clipboard-\(formatter.string(from: Date())).\(ext)"
    }
}
