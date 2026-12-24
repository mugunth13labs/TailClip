import Foundation

struct RemotePhotoServerInfo: Codable, Sendable, Equatable {
    let host: String
    let port: UInt16
    let accessMode: String?

    enum CodingKeys: String, CodingKey {
        case host
        case port
        case accessMode = "access_mode"
    }

    init(host: String, port: UInt16, accessMode: String? = nil) {
        self.host = host
        self.port = port
        self.accessMode = accessMode
    }
}

struct ConnectedClientInfo: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let freeBytes: UInt64?
    let connectedAt: Date
    let capabilities: [String]?
    let fsServer: RemoteFSServerInfo?
    let photoServer: RemotePhotoServerInfo?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case freeBytes = "free_bytes"
        case connectedAt = "connected_at"
        case capabilities
        case fsServer = "fs_server"
        case photoServer = "photo_server"
    }

    init(
        id: UUID,
        name: String,
        freeBytes: UInt64? = nil,
        connectedAt: Date = Date(),
        capabilities: [String]? = nil,
        fsServer: RemoteFSServerInfo? = nil,
        photoServer: RemotePhotoServerInfo? = nil
    ) {
        self.id = id
        self.name = name
        self.freeBytes = freeBytes
        self.connectedAt = connectedAt
        self.capabilities = capabilities
        self.fsServer = fsServer
        self.photoServer = photoServer
    }

    var supportsFileExplorer: Bool {
        guard let fsServer, !fsServer.shares.isEmpty else { return false }
        return capabilities?.contains("fs-explorer") ?? false
    }

    var supportsPhotoExplorer: Bool {
        guard photoServer != nil else { return false }
        return capabilities?.contains("photo-explorer") ?? false
    }
}

enum TransferDirection: String, Sendable {
    case upload
    case download
}

enum TransferKind: String, Sendable {
    case text
    case image
    case file
}

struct ActiveFileProgress: Sendable, Equatable {
    let id: UUID
    let filename: String
    let bytesTransferred: UInt64
    let totalBytes: UInt64
}

struct FailedTransferItem: Sendable, Equatable {
    let url: URL?
    let filename: String
    let reason: String
}

struct TransferProgress: Sendable, Equatable {
    let transferID: UUID
    let direction: TransferDirection
    let filename: String
    let deviceName: String
    let bytesTransferred: UInt64
    let totalBytes: UInt64
    let totalFiles: Int
    let completedFiles: Int
    let failedFiles: Int
    let activeFiles: [ActiveFileProgress]

    var remainingFiles: Int {
        max(0, totalFiles - completedFiles - failedFiles)
    }

    init(
        transferID: UUID,
        direction: TransferDirection,
        filename: String,
        deviceName: String,
        bytesTransferred: UInt64,
        totalBytes: UInt64,
        totalFiles: Int = 1,
        completedFiles: Int = 0,
        failedFiles: Int = 0,
        activeFiles: [ActiveFileProgress] = []
    ) {
        self.transferID = transferID
        self.direction = direction
        self.filename = filename
        self.deviceName = deviceName
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.totalFiles = totalFiles
        self.completedFiles = completedFiles
        self.failedFiles = failedFiles
        self.activeFiles = activeFiles
    }
}

struct TransferOutcome: Sendable, Equatable {
    let transferID: UUID
    let direction: TransferDirection
    let filename: String
    let deviceName: String
    let success: Bool
    let message: String
    let totalFiles: Int
    let succeededFiles: Int
    let failedItems: [FailedTransferItem]
    let targetSessionIDs: Set<UUID>
    let cancelled: Bool

    var hasRetryableFailures: Bool {
        !cancelled && failedItems.contains(where: { $0.url != nil })
    }

    init(
        transferID: UUID,
        direction: TransferDirection,
        filename: String,
        deviceName: String,
        success: Bool,
        message: String,
        totalFiles: Int = 1,
        succeededFiles: Int? = nil,
        failedItems: [FailedTransferItem] = [],
        targetSessionIDs: Set<UUID> = [],
        cancelled: Bool = false
    ) {
        self.transferID = transferID
        self.direction = direction
        self.filename = filename
        self.deviceName = deviceName
        self.success = success
        self.message = message
        self.totalFiles = totalFiles
        self.succeededFiles = succeededFiles ?? (success ? 1 : 0)
        self.failedItems = failedItems
        self.targetSessionIDs = targetSessionIDs
        self.cancelled = cancelled
    }
}

enum InboundClip: Sendable {
    case text(text: String, sha256: String, deviceName: String)
    case image(savedURL: URL, data: Data, mime: String, filename: String, deviceName: String)
    case file(savedURL: URL, filename: String, mime: String, size: UInt64, deviceName: String)
}

enum StagedPayload: Sendable {
    case file(url: URL, filename: String, mime: String, size: UInt64, deleteAfterCompletion: Bool)
    case data(data: Data, filename: String, mime: String)

    var filename: String {
        switch self {
        case .file(_, let filename, _, _, _): return filename
        case .data(_, let filename, _): return filename
        }
    }

    var mime: String {
        switch self {
        case .file(_, _, let mime, _, _): return mime
        case .data(_, _, let mime): return mime
        }
    }

    var size: UInt64 {
        switch self {
        case .file(_, _, _, let size, _): return size
        case .data(let data, _, _): return UInt64(data.count)
        }
    }
}

struct StagedOfferBatch: Sendable {
    let batchID: UUID
    let kind: TransferKind
    let filename: String
    let mime: String
    let size: UInt64
    let offersBySession: [UUID: String]
}

protocol ServerEventHandler: AnyObject, Sendable {
    func serverDidUpdateClients(_ clients: [ConnectedClientInfo])
    func serverDidReceiveClip(_ clip: InboundClip)
    func serverDidUpdateTransferProgress(_ progress: TransferProgress)
    func serverDidFinishTransfer(_ outcome: TransferOutcome)
}

final class TransferStaging: @unchecked Sendable {
    private struct BatchRecord {
        let batchID: UUID
        let kind: TransferKind
        let payload: StagedPayload
        var pendingSessionIDs: Set<UUID>
        var offersBySession: [UUID: String]
        var activeDownloads: Int
        var activeOfferIDs: [String: Int]
        var lastActivityAt: Date
        var cancelled: Bool
    }

    private let ttlSeconds: TimeInterval
    private let lock = NSLock()
    private var batches: [UUID: BatchRecord] = [:]
    private var offerIndex: [String: (batchID: UUID, sessionID: UUID)] = [:]

    init(ttlSeconds: TimeInterval = 120) {
        self.ttlSeconds = ttlSeconds
    }

    func stage(kind: TransferKind, payload: StagedPayload, targetSessionIDs: Set<UUID>) -> StagedOfferBatch {
        let batchID = UUID()
        guard !targetSessionIDs.isEmpty else {
            return StagedOfferBatch(
                batchID: batchID,
                kind: kind,
                filename: payload.filename,
                mime: payload.mime,
                size: payload.size,
                offersBySession: [:]
            )
        }

        let now = Date()
        var offersBySession: [UUID: String] = [:]
        offersBySession.reserveCapacity(targetSessionIDs.count)

        lock.lock()
        for sessionID in targetSessionIDs {
            let offerID = UUID().uuidString.lowercased()
            offersBySession[sessionID] = offerID
            offerIndex[offerID] = (batchID: batchID, sessionID: sessionID)
        }

        let record = BatchRecord(
            batchID: batchID,
            kind: kind,
            payload: payload,
            pendingSessionIDs: targetSessionIDs,
            offersBySession: offersBySession,
            activeDownloads: 0,
            activeOfferIDs: [:],
            lastActivityAt: now,
            cancelled: false
        )
        batches[batchID] = record
        lock.unlock()

        return StagedOfferBatch(
            batchID: batchID,
            kind: kind,
            filename: payload.filename,
            mime: payload.mime,
            size: payload.size,
            offersBySession: offersBySession
        )
    }

    func resolveOffer(offerID: String) -> (batchID: UUID, sessionID: UUID, payload: StagedPayload)? {
        let normalized = offerID.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard let entry = offerIndex[normalized],
              let batch = batches[entry.batchID],
              !batch.cancelled else {
            return nil
        }
        return (batchID: entry.batchID, sessionID: entry.sessionID, payload: batch.payload)
    }

    func markDownloadStarted(offerID: String) {
        let normalized = offerID.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard let entry = offerIndex[normalized],
              var batch = batches[entry.batchID] else {
            return
        }
        batch.activeDownloads += 1
        batch.activeOfferIDs[normalized, default: 0] += 1
        batch.lastActivityAt = Date()
        batches[entry.batchID] = batch
    }

    func markDownloadFinished(offerID: String) {
        let normalized = offerID.lowercased()
        var cleanupURL: URL?

        lock.lock()
        if let entry = offerIndex[normalized],
           var batch = batches[entry.batchID] {
            batch.activeDownloads = max(0, batch.activeDownloads - 1)
            if let count = batch.activeOfferIDs[normalized] {
                if count <= 1 {
                    batch.activeOfferIDs.removeValue(forKey: normalized)
                } else {
                    batch.activeOfferIDs[normalized] = count - 1
                }
            }
            batch.pendingSessionIDs.remove(entry.sessionID)
            batch.offersBySession.removeValue(forKey: entry.sessionID)
            if batch.activeOfferIDs[normalized] == nil {
                offerIndex.removeValue(forKey: normalized)
            }
            batch.lastActivityAt = Date()

            if (batch.pendingSessionIDs.isEmpty || batch.cancelled) && batch.activeDownloads == 0 {
                cleanupURL = removeBatchLocked(entry.batchID, from: batch)
            } else {
                batches[entry.batchID] = batch
            }
        }
        lock.unlock()

        if let cleanupURL {
            try? FileManager.default.removeItem(at: cleanupURL)
        }
    }

    func markRejected(offerID: String) -> (batchID: UUID, sessionID: UUID, filename: String)? {
        let normalized = offerID.lowercased()
        var cleanupURL: URL?
        var result: (batchID: UUID, sessionID: UUID, filename: String)?

        lock.lock()
        if let entry = offerIndex[normalized],
           var batch = batches[entry.batchID] {
            result = (batchID: entry.batchID, sessionID: entry.sessionID, filename: batch.payload.filename)
            batch.pendingSessionIDs.remove(entry.sessionID)
            batch.offersBySession.removeValue(forKey: entry.sessionID)
            if batch.activeOfferIDs[normalized] == nil {
                offerIndex.removeValue(forKey: normalized)
            }
            batch.lastActivityAt = Date()

            if batch.pendingSessionIDs.isEmpty && batch.activeDownloads == 0 {
                cleanupURL = removeBatchLocked(entry.batchID, from: batch)
            } else {
                batches[entry.batchID] = batch
            }
        }
        lock.unlock()

        if let cleanupURL {
            try? FileManager.default.removeItem(at: cleanupURL)
        }
        return result
    }

    func removeSession(_ sessionID: UUID) {
        var cleanupURLs: [URL] = []

        lock.lock()
        let batchIDs = Array(batches.keys)
        for batchID in batchIDs {
            guard var batch = batches[batchID] else { continue }
            let hadSession = batch.pendingSessionIDs.contains(sessionID) || batch.offersBySession[sessionID] != nil
            guard hadSession else { continue }

            batch.pendingSessionIDs.remove(sessionID)
            if let offerID = batch.offersBySession[sessionID],
               batch.activeOfferIDs[offerID] == nil {
                batch.offersBySession.removeValue(forKey: sessionID)
                offerIndex.removeValue(forKey: offerID)
            }

            if batch.pendingSessionIDs.isEmpty && batch.activeDownloads == 0 {
                if let url = removeBatchLocked(batchID, from: batch) {
                    cleanupURLs.append(url)
                }
            } else {
                batches[batchID] = batch
            }
        }
        lock.unlock()

        for url in cleanupURLs {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func sweepExpired(now: Date = Date()) -> [UUID] {
        var expiredIDs: [UUID] = []
        var cleanupURLs: [URL] = []

        lock.lock()
        for (batchID, batch) in batches {
            guard batch.activeDownloads == 0 else { continue }
            if now.timeIntervalSince(batch.lastActivityAt) >= ttlSeconds {
                expiredIDs.append(batchID)
                if let url = removeBatchLocked(batchID, from: batch) {
                    cleanupURLs.append(url)
                }
            }
        }
        lock.unlock()

        for url in cleanupURLs {
            try? FileManager.default.removeItem(at: url)
        }
        return expiredIDs
    }

    func activeBatchCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return batches.count
    }

    func cancelBatch(_ batchID: UUID) -> (filename: String, sessionCount: Int)? {
        var cleanupURL: URL?
        var info: (filename: String, sessionCount: Int)?

        lock.lock()
        if var batch = batches[batchID] {
            info = (filename: batch.payload.filename, sessionCount: max(1, batch.offersBySession.count))
            batch.cancelled = true
            batch.pendingSessionIDs.removeAll()
            for (sessionID, offerID) in batch.offersBySession where batch.activeOfferIDs[offerID] == nil {
                offerIndex.removeValue(forKey: offerID)
                batch.offersBySession.removeValue(forKey: sessionID)
            }
            if batch.activeDownloads == 0 {
                cleanupURL = removeBatchLocked(batchID, from: batch)
            } else {
                batches[batchID] = batch
            }
        }
        lock.unlock()

        if let cleanupURL {
            try? FileManager.default.removeItem(at: cleanupURL)
        }
        return info
    }

    private func removeBatchLocked(_ batchID: UUID, from batch: BatchRecord) -> URL? {
        batches.removeValue(forKey: batchID)
        for (_, offerID) in batch.offersBySession {
            offerIndex.removeValue(forKey: offerID)
        }
        if case .file(let url, _, _, _, let deleteAfterCompletion) = batch.payload,
           deleteAfterCompletion {
            return url
        }
        return nil
    }
}
