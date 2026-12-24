import CryptoKit
import Foundation
import Network

enum HTTPWebSocketServerError: Error, LocalizedError {
    case invalidPort(UInt16)
    case listenerFailed(Error)

    var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "Invalid TCP port: \(port)"
        case .listenerFailed(let error):
            return "Server listener failed: \(error.localizedDescription)"
        }
    }
}

final class HTTPWebSocketServer: @unchecked Sendable {
    struct QueuedOutboundFile: Sendable {
        let url: URL
        let filename: String
        let mime: String
        let size: UInt64
    }

    private static let chunkSize = 65_536
    private static let headroomBytes: UInt64 = 52_428_800 // 50 MB
    private static let maxTextClipBytes: UInt64 = 1_048_576 // 1 MB
    private static let maxHeaderBytes = 65_536
    private static let websocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let pingInterval: TimeInterval = 30
    private static let staleTimeout: TimeInterval = 75
    private static let progressThrottleInterval: TimeInterval = 0.1

    private struct OutboundBatchTracker {
        let batchID: UUID
        let parentJobID: UUID?
        let filename: String
        let deviceName: String
        let totalBytes: UInt64
        var targetSessions: Set<UUID>
        var bytesByOffer: [String: UInt64]
        var rejectedDevices: [String]
        var succeededCount: Int
        var cancelled: Bool
        var lastProgressAt: Date
    }

    private struct ActiveJobFile {
        let item: QueuedOutboundFile
        let batchID: UUID
        let expectedBytes: UInt64
        var bytesTransferred: UInt64
    }

    private struct OutboundMultiFileJob {
        let jobID: UUID
        let summaryFilename: String
        let targetSessionIDs: Set<UUID>
        let initialTargetCount: Int
        let deviceName: String
        let maxConcurrent: Int
        let totalFiles: Int
        var totalBytes: UInt64
        var pendingItems: [QueuedOutboundFile]
        var activeBatchOrder: [UUID]
        var activeFilesByBatchID: [UUID: ActiveJobFile]
        var completedBytes: UInt64
        var succeededFiles: Int
        var failedItems: [FailedTransferItem]
        var cancelled: Bool
        var lastProgressAt: Date
    }

    private struct PendingWebSocketOffer {
        let connection: NWConnection
        let jsonPayload: Data
    }

    private struct ChildBatchCompletionEffects {
        var wsOffersToSend: [PendingWebSocketOffer] = []
        var progressToEmit: TransferProgress?
        var outcomeToEmit: TransferOutcome?
    }

    private struct ActiveInboundUpload {
        let uploadID: UUID
        let connection: NWConnection
        let tempURL: URL
        var fileHandle: FileHandle?
        var cancelled: Bool
    }

    private struct ActiveOutboundStream {
        let streamID: UUID
        let batchID: UUID
        let sessionID: UUID
        let offerID: String
        let connection: NWConnection
        var cancelled: Bool
    }

    private final class WebSocketSession: @unchecked Sendable {
        let id: UUID
        var name: String
        var freeBytes: UInt64?
        var capabilities: [String]?
        var fsServer: RemoteFSServerInfo?
        var photoServer: RemotePhotoServerInfo?
        let connectedAt: Date
        var lastActivityAt: Date
        var lastPingSentAt: Date
        let connection: NWConnection
        var closed: Bool = false

        init(id: UUID, name: String, connection: NWConnection, now: Date = Date()) {
            self.id = id
            self.name = name
            self.connectedAt = now
            self.lastActivityAt = now
            self.lastPingSentAt = now
            self.connection = connection
        }

        var info: ConnectedClientInfo {
            ConnectedClientInfo(
                id: id,
                name: name,
                freeBytes: freeBytes,
                connectedAt: connectedAt,
                capabilities: capabilities,
                fsServer: fsServer,
                photoServer: photoServer
            )
        }
    }

    struct ParsedDeviceInfo: Sendable, Equatable {
        let freeBytes: UInt64?
        let capabilities: [String]?
        let fsServer: RemoteFSServerInfo?
        let photoServer: RemotePhotoServerInfo?
    }

    static func parseDeviceInfoPayload(_ data: Data) -> ParsedDeviceInfo? {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              (json["type"] as? String) == "device_info" else {
            return nil
        }

        let freeBytes: UInt64?
        if let num = json["free_bytes"] as? NSNumber {
            freeBytes = num.int64Value >= 0 ? num.uint64Value : nil
        } else {
            freeBytes = nil
        }

        let capabilities: [String]?
        if let rawCaps = json["capabilities"] as? [String] {
            capabilities = rawCaps
        } else {
            capabilities = nil
        }

        let fsServer: RemoteFSServerInfo?
        if let rawFS = json["fs_server"] as? [String: Any],
           let fsData = try? JSONSerialization.data(withJSONObject: rawFS, options: []),
           let decodedFS = try? JSONDecoder().decode(RemoteFSServerInfo.self, from: fsData),
           !decodedFS.host.isEmpty,
           decodedFS.port > 0 {
            fsServer = decodedFS
        } else {
            fsServer = nil
        }

        let photoServer: RemotePhotoServerInfo?
        if let rawPhoto = json["photo_server"] as? [String: Any],
           let photoData = try? JSONSerialization.data(withJSONObject: rawPhoto, options: []),
           let decodedPhoto = try? JSONDecoder().decode(RemotePhotoServerInfo.self, from: photoData),
           !decodedPhoto.host.isEmpty,
           decodedPhoto.port > 0 {
            photoServer = decodedPhoto
        } else {
            photoServer = nil
        }

        return ParsedDeviceInfo(
            freeBytes: freeBytes,
            capabilities: capabilities,
            fsServer: fsServer,
            photoServer: photoServer
        )
    }

    private struct ParsedHTTPRequest {
        let method: String
        let path: String
        let queryToken: String?
        let headers: [String: String]
        let remainder: Data
    }

    private let config: TailClipConfig
    private let bindAddress: String
    private let requestedPort: UInt16
    private let staging: TransferStaging
    private let queue = DispatchQueue(label: "com.mugunth13labs.tailclip.http-ws-server")
    private let lock = NSLock()

    weak var eventHandler: ServerEventHandler?

    private var token: String
    private var paused: Bool
    private var listener: NWListener?
    private var maintenanceTimer: DispatchSourceTimer?
    private var _actualPort: UInt16 = 0
    private var sessions: [UUID: WebSocketSession] = [:]
    private var batchTrackers: [UUID: OutboundBatchTracker] = [:]
    private var multiFileJobs: [UUID: OutboundMultiFileJob] = [:]
    private var batchToJobID: [UUID: UUID] = [:]
    private var activeOutboundStreams: [UUID: ActiveOutboundStream] = [:]
    private var activeInboundUploads: [UUID: ActiveInboundUpload] = [:]

    init(
        config: TailClipConfig,
        bindAddress: String,
        port: UInt16,
        token: String,
        staging: TransferStaging = TransferStaging(),
        eventHandler: ServerEventHandler? = nil
    ) {
        self.config = config
        self.bindAddress = bindAddress
        self.requestedPort = port
        self.token = token.lowercased()
        self.paused = config.paused
        self.staging = staging
        self.eventHandler = eventHandler
    }

    deinit {
        stop()
    }

    var actualPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _actualPort
    }

    var isPaused: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return paused
        }
        set {
            lock.lock()
            paused = newValue
            lock.unlock()
        }
    }

    func updateToken(_ newToken: String) {
        lock.lock()
        token = newToken.lowercased()
        lock.unlock()
    }

    func connectedClients() -> [ConnectedClientInfo] {
        lock.lock()
        let list = sessions.values.map { $0.info }.sorted { $0.connectedAt < $1.connectedAt }
        lock.unlock()
        return list
    }

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if let ipOptions = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }

        let nwPort: NWEndpoint.Port
        if requestedPort == 0 {
            nwPort = .any
        } else if let explicitPort = NWEndpoint.Port(rawValue: requestedPort) {
            nwPort = explicitPort
        } else {
            throw HTTPWebSocketServerError.invalidPort(requestedPort)
        }

        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(bindAddress),
            port: nwPort
        )

        let newListener = try NWListener(using: parameters)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false

                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return false }
                    resumed = true
                    return true
                }
            }
            let gate = ResumeGate()

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let boundPort = newListener.port?.rawValue ?? self.requestedPort
                    self.lock.lock()
                    self._actualPort = boundPort
                    self.listener = newListener
                    self.lock.unlock()

                    self.startMaintenanceTimer()

                    if gate.claim() {
                        continuation.resume()
                    }

                case .failed(let error):
                    if gate.claim() {
                        newListener.cancel()
                        continuation.resume(throwing: HTTPWebSocketServerError.listenerFailed(error))
                    }

                case .cancelled:
                    if gate.claim() {
                        continuation.resume(throwing: CancellationError())
                    }

                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection)
            }

            newListener.start(queue: self.queue)
        }
    }

    func stop() {
        lock.lock()
        let activeListener = listener
        listener = nil
        _actualPort = 0

        let timer = maintenanceTimer
        maintenanceTimer = nil

        let currentSessions = Array(sessions.values)
        sessions.removeAll()

        let currentStreams = Array(activeOutboundStreams.values)
        activeOutboundStreams.removeAll()

        let currentUploads = Array(activeInboundUploads.values)
        activeInboundUploads.removeAll()

        batchTrackers.removeAll()
        multiFileJobs.removeAll()
        batchToJobID.removeAll()
        lock.unlock()

        timer?.cancel()
        activeListener?.cancel()

        for session in currentSessions {
            session.closed = true
            session.connection.cancel()
        }
        for stream in currentStreams {
            stream.connection.cancel()
        }
        for upload in currentUploads {
            try? upload.fileHandle?.close()
            try? FileManager.default.removeItem(at: upload.tempURL)
            upload.connection.cancel()
        }
    }

    @discardableResult
    func sendText(_ text: String, sha256: String, targetSessionIDs: Set<UUID>? = nil) -> Int {
        let payload: [String: Any] = [
            "type": "text",
            "text": text,
            "sha256": sha256
        ]
        guard let jsonString = Self.jsonString(from: payload) else { return 0 }

        lock.lock()
        let targets: [WebSocketSession]
        if let targetSessionIDs {
            targets = targetSessionIDs.compactMap { sessions[$0] }
        } else {
            targets = Array(sessions.values)
        }
        lock.unlock()

        let data = Data(jsonString.utf8)
        for session in targets {
            sendWebSocketFrame(opcode: 0x1, payload: data, on: session.connection)
        }
        return targets.count
    }

    func stageAndOffer(kind: TransferKind, payload: StagedPayload, targetSessionIDs: Set<UUID>) -> UUID? {
        lock.lock()
        let validSessions = targetSessionIDs.compactMap { sessions[$0] }
        lock.unlock()

        guard !validSessions.isEmpty else {
            return nil
        }

        let validIDs = Set(validSessions.map(\.id))
        let batch = staging.stage(kind: kind, payload: payload, targetSessionIDs: validIDs)
        guard !batch.offersBySession.isEmpty else {
            return nil
        }

        let deviceLabel: String
        if validSessions.count > 1 {
            deviceLabel = "All (\(validSessions.count))"
        } else {
            deviceLabel = validSessions.first?.name ?? "Android"
        }

        let totalBytes = payload.size * UInt64(validSessions.count)
        let tracker = OutboundBatchTracker(
            batchID: batch.batchID,
            parentJobID: nil,
            filename: batch.filename,
            deviceName: deviceLabel,
            totalBytes: totalBytes,
            targetSessions: validIDs,
            bytesByOffer: [:],
            rejectedDevices: [],
            succeededCount: 0,
            cancelled: false,
            lastProgressAt: .distantPast
        )

        lock.lock()
        batchTrackers[batch.batchID] = tracker
        lock.unlock()

        for session in validSessions {
            guard let offerID = batch.offersBySession[session.id] else { continue }
            let message: [String: Any] = [
                "type": kind.rawValue,
                "id": offerID,
                "filename": batch.filename,
                "mime": batch.mime,
                "size": batch.size
            ]
            if let json = Self.jsonString(from: message) {
                sendWebSocketFrame(opcode: 0x1, payload: Data(json.utf8), on: session.connection)
            }
        }

        return batch.batchID
    }

    func stageAndOfferFiles(
        _ files: [QueuedOutboundFile],
        targetSessionIDs: Set<UUID>,
        maxConcurrent: Int = 3
    ) -> UUID? {
        guard !files.isEmpty else {
            return nil
        }
        let effectiveMax = max(1, maxConcurrent)

        lock.lock()
        let validSessions = targetSessionIDs.compactMap { sessions[$0] }
        guard !validSessions.isEmpty else {
            lock.unlock()
            return nil
        }

        let validIDs = Set(validSessions.map(\.id))
        let deviceName = validSessions.count > 1 ? "All (\(validSessions.count))" : (validSessions.first?.name ?? "Android")
        let summaryFilename = files.count == 1 ? files[0].filename : "\(files[0].filename) + \(files.count - 1) more"
        let totalBytes = files.reduce(UInt64(0)) { $0 &+ ($1.size &* UInt64(validSessions.count)) }

        let jobID = UUID()
        let initialCount = min(effectiveMax, files.count)
        let initialItems = Array(files.prefix(initialCount))
        let pendingItems = Array(files.dropFirst(initialCount))

        var activeBatchOrder: [UUID] = []
        var activeFilesByBatchID: [UUID: ActiveJobFile] = [:]
        var wsOffersToSend: [PendingWebSocketOffer] = []

        for item in initialItems {
            let expectedBytes = item.size &* UInt64(validSessions.count)
            let batch = staging.stage(
                kind: .file,
                payload: .file(
                    url: item.url,
                    filename: item.filename,
                    mime: item.mime,
                    size: item.size,
                    deleteAfterCompletion: false
                ),
                targetSessionIDs: validIDs
            )
            let tracker = OutboundBatchTracker(
                batchID: batch.batchID,
                parentJobID: jobID,
                filename: batch.filename,
                deviceName: deviceName,
                totalBytes: expectedBytes,
                targetSessions: validIDs,
                bytesByOffer: [:],
                rejectedDevices: [],
                succeededCount: 0,
                cancelled: false,
                lastProgressAt: .distantPast
            )
            batchTrackers[batch.batchID] = tracker
            batchToJobID[batch.batchID] = jobID
            activeBatchOrder.append(batch.batchID)
            activeFilesByBatchID[batch.batchID] = ActiveJobFile(
                item: item,
                batchID: batch.batchID,
                expectedBytes: expectedBytes,
                bytesTransferred: 0
            )
            appendWebSocketOffers(from: batch, sessions: validSessions, into: &wsOffersToSend)
        }

        let job = OutboundMultiFileJob(
            jobID: jobID,
            summaryFilename: summaryFilename,
            targetSessionIDs: validIDs,
            initialTargetCount: validSessions.count,
            deviceName: deviceName,
            maxConcurrent: effectiveMax,
            totalFiles: files.count,
            totalBytes: totalBytes,
            pendingItems: pendingItems,
            activeBatchOrder: activeBatchOrder,
            activeFilesByBatchID: activeFilesByBatchID,
            completedBytes: 0,
            succeededFiles: 0,
            failedItems: [],
            cancelled: false,
            lastProgressAt: Date()
        )
        multiFileJobs[jobID] = job
        let initialProgress = makeMultiFileProgressLocked(job: job)
        lock.unlock()

        sendPendingWebSocketOffers(wsOffersToSend)
        eventHandler?.serverDidUpdateTransferProgress(initialProgress)

        return jobID
    }

    func cancelTransfer(id: UUID) {
        var streamsToCancel: [ActiveOutboundStream] = []
        var cancelledBatchTracker: OutboundBatchTracker?
        var cancelledJob: OutboundMultiFileJob?
        var cancelledChildBatchIDs: [UUID] = []
        var uploadToCancel: ActiveInboundUpload?

        lock.lock()
        if var job = multiFileJobs.removeValue(forKey: id) {
            job.cancelled = true
            job.pendingItems.removeAll()
            cancelledJob = job

            let childIDs = Array(job.activeBatchOrder)
            cancelledChildBatchIDs = childIDs
            let childIDSet = Set(childIDs)

            for childBatchID in childIDs {
                batchToJobID.removeValue(forKey: childBatchID)
                if var tracker = batchTrackers.removeValue(forKey: childBatchID) {
                    tracker.cancelled = true
                }
            }

            for (streamID, var stream) in activeOutboundStreams where childIDSet.contains(stream.batchID) {
                stream.cancelled = true
                activeOutboundStreams[streamID] = stream
                streamsToCancel.append(stream)
            }
        } else if var tracker = batchTrackers[id] {
            tracker.cancelled = true
            batchTrackers.removeValue(forKey: id)
            cancelledBatchTracker = tracker

            for (streamID, var stream) in activeOutboundStreams where stream.batchID == id {
                stream.cancelled = true
                activeOutboundStreams[streamID] = stream
                streamsToCancel.append(stream)
            }
        }

        if var upload = activeInboundUploads[id] {
            upload.cancelled = true
            activeInboundUploads[id] = upload
            uploadToCancel = upload
        }
        lock.unlock()

        if let cancelledJob {
            for childBatchID in cancelledChildBatchIDs {
                _ = staging.cancelBatch(childBatchID)
            }
            for stream in streamsToCancel {
                stream.connection.cancel()
            }
            let message = cancelledJob.succeededFiles > 0
                ? "Cancelled (\(cancelledJob.succeededFiles) of \(cancelledJob.totalFiles) sent)"
                : "Cancelled"
            eventHandler?.serverDidFinishTransfer(
                TransferOutcome(
                    transferID: id,
                    direction: .upload,
                    filename: cancelledJob.summaryFilename,
                    deviceName: cancelledJob.deviceName,
                    success: false,
                    message: message,
                    totalFiles: cancelledJob.totalFiles,
                    succeededFiles: cancelledJob.succeededFiles,
                    failedItems: cancelledJob.failedItems,
                    targetSessionIDs: cancelledJob.targetSessionIDs,
                    cancelled: true
                )
            )
        } else if let cancelledBatchTracker {
            _ = staging.cancelBatch(id)
            for stream in streamsToCancel {
                stream.connection.cancel()
            }
            eventHandler?.serverDidFinishTransfer(
                TransferOutcome(
                    transferID: id,
                    direction: .upload,
                    filename: cancelledBatchTracker.filename,
                    deviceName: cancelledBatchTracker.deviceName,
                    success: false,
                    message: "Cancelled",
                    cancelled: true
                )
            )
        }

        if let uploadToCancel {
            uploadToCancel.connection.cancel()
        }
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        let maxLen = max(a.count, b.count)
        for i in 0..<maxLen {
            let byteA = i < a.count ? a[i] : 0
            let byteB = i < b.count ? b[i] : 0
            diff |= (byteA ^ byteB)
        }
        return diff == 0
    }

    // MARK: - Maintenance Timer

    private func startMaintenanceTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            self?.runMaintenanceTick()
        }

        lock.lock()
        maintenanceTimer?.cancel()
        maintenanceTimer = timer
        lock.unlock()

        timer.resume()
    }

    private func runMaintenanceTick() {
        let expiredBatches = staging.sweepExpired()
        var expiredOutcomes: [TransferOutcome] = []
        var expiredEffects: [ChildBatchCompletionEffects] = []
        if !expiredBatches.isEmpty {
            lock.lock()
            for batchID in expiredBatches {
                if let tracker = batchTrackers.removeValue(forKey: batchID) {
                    if tracker.parentJobID != nil {
                        let reason = tracker.rejectedDevices.isEmpty
                            ? "Transfer expired"
                            : tracker.rejectedDevices.joined(separator: "; ")
                        let effects = handleChildBatchFinishedLocked(
                            batchID: batchID,
                            tracker: tracker,
                            success: false,
                            reason: reason
                        )
                        expiredEffects.append(effects)
                    } else {
                        let success = tracker.succeededCount > 0
                        let message = success ? "Sent with warnings (remaining targets timed out)" : "Transfer expired"
                        expiredOutcomes.append(
                            TransferOutcome(
                                transferID: batchID,
                                direction: .upload,
                                filename: tracker.filename,
                                deviceName: tracker.deviceName,
                                success: success,
                                message: message
                            )
                        )
                    }
                }
            }
            lock.unlock()
        }

        for effects in expiredEffects {
            emitChildBatchEffects(effects)
        }

        for outcome in expiredOutcomes {
            eventHandler?.serverDidFinishTransfer(outcome)
        }

        let now = Date()
        var sessionsToPing: [WebSocketSession] = []
        var staleSessions: [WebSocketSession] = []

        lock.lock()
        for session in sessions.values {
            if now.timeIntervalSince(session.lastActivityAt) >= Self.staleTimeout {
                staleSessions.append(session)
            } else if now.timeIntervalSince(session.lastPingSentAt) >= Self.pingInterval {
                session.lastPingSentAt = now
                sessionsToPing.append(session)
            }
        }
        lock.unlock()

        for session in sessionsToPing {
            sendWebSocketFrame(opcode: 0x9, payload: Data("tc13".utf8), on: session.connection)
        }

        for session in staleSessions {
            closeWebSocketSession(session, closeCode: nil)
        }
    }

    // MARK: - Connection & HTTP Header Parsing

    private func handleIncomingConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHTTPRequest(on: connection, buffer: Data())
    }

    private func readHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }

            if let separatorRange = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<separatorRange.lowerBound]
                let remainder = Data(accumulated[separatorRange.upperBound...])
                guard let request = self.parseHTTPRequest(headerData: Data(headerData), remainder: remainder) else {
                    self.sendJSONError(
                        on: connection,
                        status: "400 Bad Request",
                        jsonObject: ["error": "bad_request"]
                    )
                    return
                }
                self.routeRequest(request, on: connection)
                return
            }

            if accumulated.count > Self.maxHeaderBytes {
                self.sendJSONError(
                    on: connection,
                    status: "400 Bad Request",
                    jsonObject: ["error": "header_too_large"]
                )
                return
            }

            if isComplete || error != nil {
                connection.cancel()
                return
            }

            self.readHTTPRequest(on: connection, buffer: accumulated)
        }
    }

    private func parseHTTPRequest(headerData: Data, remainder: Data) -> ParsedHTTPRequest? {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        let components = URLComponents(string: "http://localhost" + rawTarget)
        let path = components?.path ?? rawTarget
        let queryToken = components?.queryItems?.first(where: { $0.name == "token" })?.value

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = headers[key], !existing.isEmpty {
                headers[key] = "\(existing), \(value)"
            } else {
                headers[key] = value
            }
        }

        return ParsedHTTPRequest(
            method: method,
            path: path,
            queryToken: queryToken,
            headers: headers,
            remainder: remainder
        )
    }

    private func isAuthorized(_ request: ParsedHTTPRequest) -> Bool {
        var presented: String?
        if let authHeader = request.headers["authorization"] {
            let trimmed = authHeader.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("bearer ") {
                presented = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        }
        if presented == nil, let queryToken = request.queryToken {
            presented = queryToken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard let candidate = presented, !candidate.isEmpty else {
            return false
        }

        lock.lock()
        let activeToken = token
        lock.unlock()

        return Self.constantTimeEquals(candidate, activeToken)
    }

    private func routeRequest(_ request: ParsedHTTPRequest, on connection: NWConnection) {
        guard isAuthorized(request) else {
            sendJSONError(on: connection, status: "401 Unauthorized", jsonObject: ["error": "unauthorized"])
            return
        }

        if request.method == "GET" && request.path == "/health" {
            handleHealth(on: connection)
            return
        }

        if request.method == "GET" && request.path == "/ws" {
            handleWebSocketUpgrade(request, on: connection)
            return
        }

        if request.method == "GET" && request.path.hasPrefix("/transfer/") {
            let offerID = String(request.path.dropFirst("/transfer/".count))
            handleTransferDownload(offerID: offerID, on: connection)
            return
        }

        if request.method == "POST" && request.path == "/clip" {
            handleClipUpload(request, on: connection)
            return
        }

        sendJSONError(on: connection, status: "404 Not Found", jsonObject: ["error": "not_found"])
    }

    // MARK: - GET /health

    private func handleHealth(on connection: NWConnection) {
        lock.lock()
        let currentPaused = paused
        let clientCount = sessions.count
        lock.unlock()

        let bodyObj: [String: Any] = [
            "app": "tailclip",
            "host": config.hostName,
            "paused": currentPaused,
            "clients": clientCount
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: bodyObj, options: []) else {
            connection.cancel()
            return
        }
        sendHTTPResponse(on: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: data)
    }

    // MARK: - GET /ws (RFC 6455)

    private func handleWebSocketUpgrade(_ request: ParsedHTTPRequest, on connection: NWConnection) {
        let upgrade = request.headers["upgrade"]?.lowercased() ?? ""
        let connHeader = request.headers["connection"]?.lowercased() ?? ""
        guard upgrade == "websocket",
              connHeader.contains("upgrade"),
              let wsKey = request.headers["sec-websocket-key"],
              !wsKey.isEmpty else {
            sendJSONError(on: connection, status: "400 Bad Request", jsonObject: ["error": "invalid_websocket_upgrade"])
            return
        }

        let acceptInput = wsKey + Self.websocketGUID
        let digest = Insecure.SHA1.hash(data: Data(acceptInput.utf8))
        let acceptValue = Data(digest).base64EncodedString()

        let rawDeviceName = request.headers["x-device-name"] ?? ""
        let decodedDeviceName = (rawDeviceName.removingPercentEncoding ?? rawDeviceName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = decodedDeviceName.isEmpty ? "Android" : decodedDeviceName

        let responseHeaders =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(acceptValue)\r\n\r\n"

        let session = WebSocketSession(id: UUID(), name: deviceName, connection: connection)

        lock.lock()
        sessions[session.id] = session
        lock.unlock()

        connection.send(content: Data(responseHeaders.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                self.closeWebSocketSession(session, closeCode: nil)
                return
            }

            self.eventHandler?.serverDidUpdateClients(self.connectedClients())
            self.readWebSocketFrames(session: session, buffer: request.remainder, fragmentedTextBuffer: nil)
        })
    }

    private func readWebSocketFrames(
        session: WebSocketSession,
        buffer: Data,
        fragmentedTextBuffer: Data?
    ) {
        var currentBuffer = buffer
        var fragBuffer = fragmentedTextBuffer

        while true {
            guard currentBuffer.count >= 2 else {
                break
            }

            let byte0 = currentBuffer[currentBuffer.startIndex]
            let byte1 = currentBuffer[currentBuffer.index(after: currentBuffer.startIndex)]

            let fin = (byte0 & 0x80) != 0
            let opcode = byte0 & 0x0F
            let masked = (byte1 & 0x80) != 0
            let len7 = Int(byte1 & 0x7F)

            var headerLen = 2
            let payloadLen: Int
            if len7 == 126 {
                guard currentBuffer.count >= 4 else { break }
                let b2 = UInt16(currentBuffer[currentBuffer.startIndex + 2])
                let b3 = UInt16(currentBuffer[currentBuffer.startIndex + 3])
                payloadLen = Int((b2 << 8) | b3)
                headerLen = 4
            } else if len7 == 127 {
                guard currentBuffer.count >= 10 else { break }
                var len64: UInt64 = 0
                for i in 0..<8 {
                    len64 = (len64 << 8) | UInt64(currentBuffer[currentBuffer.startIndex + 2 + i])
                }
                guard len64 <= 4 * 1024 * 1024 else {
                    closeWebSocketSession(session, closeCode: 1009)
                    return
                }
                payloadLen = Int(len64)
                headerLen = 10
            } else {
                payloadLen = len7
            }

            let maskLen = masked ? 4 : 0
            let totalFrameLen = headerLen + maskLen + payloadLen
            guard currentBuffer.count >= totalFrameLen else {
                break
            }

            var payload = Data(currentBuffer[(currentBuffer.startIndex + headerLen + maskLen)..<(currentBuffer.startIndex + totalFrameLen)])
            if masked {
                let maskStart = currentBuffer.startIndex + headerLen
                let maskKey = [
                    currentBuffer[maskStart],
                    currentBuffer[maskStart + 1],
                    currentBuffer[maskStart + 2],
                    currentBuffer[maskStart + 3]
                ]
                for i in 0..<payload.count {
                    payload[i] ^= maskKey[i & 3]
                }
            }

            currentBuffer.removeFirst(totalFrameLen)

            lock.lock()
            session.lastActivityAt = Date()
            lock.unlock()

            switch opcode {
            case 0x1: // Text frame
                if fin {
                    handleWebSocketTextPayload(payload, session: session)
                } else {
                    fragBuffer = payload
                }

            case 0x0: // Continuation frame
                if var existing = fragBuffer {
                    existing.append(payload)
                    if existing.count > 4 * 1024 * 1024 {
                        closeWebSocketSession(session, closeCode: 1009)
                        return
                    }
                    if fin {
                        fragBuffer = nil
                        handleWebSocketTextPayload(existing, session: session)
                    } else {
                        fragBuffer = existing
                    }
                }

            case 0x2: // Binary frame — unsupported per PROTOCOL.md §6.2
                closeWebSocketSession(session, closeCode: 1003)
                return

            case 0x8: // Close frame
                closeWebSocketSession(session, closeCode: 1000)
                return

            case 0x9: // Ping frame -> Pong (0xA) echoing payload
                sendWebSocketFrame(opcode: 0xA, payload: payload, on: session.connection)

            case 0xA: // Pong frame
                break

            default:
                closeWebSocketSession(session, closeCode: 1003)
                return
            }
        }

        session.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self else {
                session.connection.cancel()
                return
            }
            if let data, !data.isEmpty {
                currentBuffer.append(data)
                self.readWebSocketFrames(session: session, buffer: currentBuffer, fragmentedTextBuffer: fragBuffer)
                return
            }
            if isComplete || error != nil {
                self.closeWebSocketSession(session, closeCode: nil)
                return
            }
            self.readWebSocketFrames(session: session, buffer: currentBuffer, fragmentedTextBuffer: fragBuffer)
        }
    }

    private func handleWebSocketTextPayload(_ data: Data, session: WebSocketSession) {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "device_info":
            guard let parsed = Self.parseDeviceInfoPayload(data) else { return }
            lock.lock()
            session.freeBytes = parsed.freeBytes
            session.capabilities = parsed.capabilities
            session.fsServer = parsed.fsServer
            session.photoServer = parsed.photoServer
            lock.unlock()
            eventHandler?.serverDidUpdateClients(connectedClients())

        case "transfer_rejected":
            guard let offerID = json["id"] as? String else { return }
            let reason = (json["reason"] as? String) ?? "rejected"
            let avail = (json["available_bytes"] as? NSNumber)?.uint64Value
            let req = (json["required_bytes"] as? NSNumber)?.uint64Value

            guard let rejected = staging.markRejected(offerID: offerID) else {
                return
            }

            let detail: String
            if reason == "insufficient_space", let avail, let req {
                let availMB = String(format: "%.1f", Double(avail) / 1_048_576.0)
                let reqMB = String(format: "%.1f", Double(req) / 1_048_576.0)
                detail = "\(session.name): Insufficient storage (\(availMB) MB free, need \(reqMB) MB)"
            } else {
                detail = "\(session.name): \(reason)"
            }

            var completedBatchOutcome: TransferOutcome?
            var effects = ChildBatchCompletionEffects()
            lock.lock()
            if var tracker = batchTrackers[rejected.batchID], !tracker.cancelled {
                tracker.targetSessions.remove(rejected.sessionID)
                tracker.rejectedDevices.append(detail)
                if tracker.targetSessions.isEmpty {
                    batchTrackers.removeValue(forKey: rejected.batchID)
                    if tracker.parentJobID != nil {
                        let reasonText = tracker.rejectedDevices.joined(separator: "; ")
                        effects = handleChildBatchFinishedLocked(
                            batchID: rejected.batchID,
                            tracker: tracker,
                            success: false,
                            reason: reasonText
                        )
                    } else {
                        let success = tracker.succeededCount > 0
                        let message = success
                            ? "Sent with warnings (\(tracker.rejectedDevices.joined(separator: "; ")))"
                            : tracker.rejectedDevices.joined(separator: "; ")
                        completedBatchOutcome = TransferOutcome(
                            transferID: tracker.batchID,
                            direction: .upload,
                            filename: tracker.filename,
                            deviceName: tracker.deviceName,
                            success: success,
                            message: message
                        )
                    }
                } else {
                    batchTrackers[rejected.batchID] = tracker
                }
            }
            lock.unlock()

            emitChildBatchEffects(effects)
            if let completedBatchOutcome {
                eventHandler?.serverDidFinishTransfer(completedBatchOutcome)
            }

        default:
            break
        }
    }

    private func sendWebSocketFrame(opcode: UInt8, payload: Data, on connection: NWConnection) {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))

        let length = payload.count
        if length <= 125 {
            frame.append(UInt8(length))
        } else if length <= 65_535 {
            frame.append(126)
            var len16 = UInt16(length).bigEndian
            frame.append(Data(bytes: &len16, count: 2))
        } else {
            frame.append(127)
            var len64 = UInt64(length).bigEndian
            frame.append(Data(bytes: &len64, count: 8))
        }
        frame.append(payload)

        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func closeWebSocketSession(_ session: WebSocketSession, closeCode: UInt16?) {
        lock.lock()
        guard !session.closed else {
            lock.unlock()
            return
        }
        session.closed = true
        sessions.removeValue(forKey: session.id)
        lock.unlock()

        staging.removeSession(session.id)
        handleBatchSessionDisconnected(session.id)

        if let closeCode {
            var codeBE = closeCode.bigEndian
            let payload = Data(bytes: &codeBE, count: 2)
            var frame = Data([0x88, UInt8(payload.count)])
            frame.append(payload)
            session.connection.send(
                content: frame,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in
                    session.connection.cancel()
                }
            )
        } else {
            session.connection.cancel()
        }

        eventHandler?.serverDidUpdateClients(connectedClients())
    }

    private func handleBatchSessionDisconnected(_ sessionID: UUID) {
        var outcomes: [TransferOutcome] = []
        var allEffects: [ChildBatchCompletionEffects] = []

        lock.lock()
        let batchIDs = Array(batchTrackers.keys)
        for batchID in batchIDs {
            guard var tracker = batchTrackers[batchID],
                  !tracker.cancelled,
                  tracker.targetSessions.contains(sessionID) else {
                continue
            }
            let hasActiveStream = activeOutboundStreams.values.contains {
                $0.batchID == batchID && $0.sessionID == sessionID
            }
            if !hasActiveStream {
                tracker.targetSessions.remove(sessionID)
                if tracker.parentJobID != nil {
                    tracker.rejectedDevices.append("Device disconnected")
                }
                if tracker.targetSessions.isEmpty {
                    batchTrackers.removeValue(forKey: batchID)
                    if tracker.parentJobID != nil {
                        let reason = tracker.rejectedDevices.isEmpty
                            ? "Device disconnected"
                            : tracker.rejectedDevices.joined(separator: "; ")
                        let effects = handleChildBatchFinishedLocked(
                            batchID: batchID,
                            tracker: tracker,
                            success: false,
                            reason: reason
                        )
                        allEffects.append(effects)
                    } else {
                        let success = tracker.succeededCount > 0
                        outcomes.append(
                            TransferOutcome(
                                transferID: batchID,
                                direction: .upload,
                                filename: tracker.filename,
                                deviceName: tracker.deviceName,
                                success: success,
                                message: success ? "Sent" : "Device disconnected"
                            )
                        )
                    }
                } else {
                    batchTrackers[batchID] = tracker
                }
            }
        }
        lock.unlock()

        for effects in allEffects {
            emitChildBatchEffects(effects)
        }

        for outcome in outcomes {
            eventHandler?.serverDidFinishTransfer(outcome)
        }
    }

    // MARK: - GET /transfer/<id>

    private func handleTransferDownload(offerID: String, on connection: NWConnection) {
        guard let resolved = staging.resolveOffer(offerID: offerID) else {
            sendJSONError(on: connection, status: "404 Not Found", jsonObject: ["error": "not_found"])
            return
        }

        staging.markDownloadStarted(offerID: offerID)

        let streamID = UUID()
        let streamRecord = ActiveOutboundStream(
            streamID: streamID,
            batchID: resolved.batchID,
            sessionID: resolved.sessionID,
            offerID: offerID,
            connection: connection,
            cancelled: false
        )

        lock.lock()
        guard let tracker = batchTrackers[resolved.batchID], !tracker.cancelled else {
            lock.unlock()
            staging.markDownloadFinished(offerID: offerID)
            sendJSONError(on: connection, status: "404 Not Found", jsonObject: ["error": "not_found"])
            return
        }
        activeOutboundStreams[streamID] = streamRecord
        lock.unlock()

        let sanitizedFilename = TailClipConfig.sanitizeFilename(resolved.payload.filename)
        let headerSafeFilename = sanitizedFilename
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let encodedFilenameStar = Self.rfc5987Encode(sanitizedFilename)
        let header =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: \(resolved.payload.mime)\r\n" +
            "Content-Length: \(resolved.payload.size)\r\n" +
            "Content-Disposition: attachment; filename=\"\(headerSafeFilename)\"; filename*=UTF-8''\(encodedFilenameStar)\r\n" +
            "Connection: close\r\n\r\n"

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                self.finishOutboundStream(
                    streamID: streamID,
                    batchID: resolved.batchID,
                    sessionID: resolved.sessionID,
                    offerID: offerID,
                    success: false,
                    errorMessage: "Connection error"
                )
                return
            }

            switch resolved.payload {
            case .data(let data, _, _):
                self.streamDataPayload(
                    data,
                    offset: 0,
                    streamID: streamID,
                    batchID: resolved.batchID,
                    sessionID: resolved.sessionID,
                    offerID: offerID,
                    on: connection
                )

            case .file(let url, _, _, let size, _):
                guard let fileHandle = try? FileHandle(forReadingFrom: url) else {
                    self.finishOutboundStream(
                        streamID: streamID,
                        batchID: resolved.batchID,
                        sessionID: resolved.sessionID,
                        offerID: offerID,
                        success: false,
                        errorMessage: "Failed to read staged file"
                    )
                    return
                }
                self.streamFilePayload(
                    fileHandle,
                    bytesSent: 0,
                    totalSize: size,
                    streamID: streamID,
                    batchID: resolved.batchID,
                    sessionID: resolved.sessionID,
                    offerID: offerID,
                    on: connection
                )
            }
        })
    }

    private func streamDataPayload(
        _ data: Data,
        offset: Int,
        streamID: UUID,
        batchID: UUID,
        sessionID: UUID,
        offerID: String,
        on connection: NWConnection
    ) {
        if isOutboundStreamCancelled(streamID) {
            finishOutboundStream(
                streamID: streamID,
                batchID: batchID,
                sessionID: sessionID,
                offerID: offerID,
                success: false,
                errorMessage: "Cancelled"
            )
            return
        }

        if offset >= data.count {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.finishOutboundStream(
                    streamID: streamID,
                    batchID: batchID,
                    sessionID: sessionID,
                    offerID: offerID,
                    success: true,
                    errorMessage: nil
                )
            })
            return
        }

        let end = min(offset + Self.chunkSize, data.count)
        let chunk = Data(data[offset..<end])
        let isFinal = end >= data.count

        connection.send(
            content: chunk,
            contentContext: isFinal ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else {
                    connection.cancel()
                    return
                }
                if error != nil {
                    self.finishOutboundStream(
                        streamID: streamID,
                        batchID: batchID,
                        sessionID: sessionID,
                        offerID: offerID,
                        success: false,
                        errorMessage: "Stream aborted"
                    )
                    return
                }
                self.recordOutboundProgress(batchID: batchID, offerID: offerID, bytesForOffer: UInt64(end), forceEmit: isFinal)
                if isFinal {
                    self.finishOutboundStream(
                        streamID: streamID,
                        batchID: batchID,
                        sessionID: sessionID,
                        offerID: offerID,
                        success: true,
                        errorMessage: nil
                    )
                } else {
                    self.streamDataPayload(
                        data,
                        offset: end,
                        streamID: streamID,
                        batchID: batchID,
                        sessionID: sessionID,
                        offerID: offerID,
                        on: connection
                    )
                }
            }
        )
    }

    private func streamFilePayload(
        _ fileHandle: FileHandle,
        bytesSent: UInt64,
        totalSize: UInt64,
        streamID: UUID,
        batchID: UUID,
        sessionID: UUID,
        offerID: String,
        on connection: NWConnection
    ) {
        if isOutboundStreamCancelled(streamID) {
            try? fileHandle.close()
            finishOutboundStream(
                streamID: streamID,
                batchID: batchID,
                sessionID: sessionID,
                offerID: offerID,
                success: false,
                errorMessage: "Cancelled"
            )
            return
        }

        let remaining = totalSize > bytesSent ? Int(min(UInt64(Self.chunkSize), totalSize - bytesSent)) : 0
        guard remaining > 0 else {
            try? fileHandle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.finishOutboundStream(
                    streamID: streamID,
                    batchID: batchID,
                    sessionID: sessionID,
                    offerID: offerID,
                    success: true,
                    errorMessage: nil
                )
            })
            return
        }

        let chunk: Data
        do {
            chunk = try fileHandle.read(upToCount: remaining) ?? Data()
        } catch {
            try? fileHandle.close()
            finishOutboundStream(
                streamID: streamID,
                batchID: batchID,
                sessionID: sessionID,
                offerID: offerID,
                success: false,
                errorMessage: "Disk read error"
            )
            return
        }

        if chunk.isEmpty {
            try? fileHandle.close()
            finishOutboundStream(
                streamID: streamID,
                batchID: batchID,
                sessionID: sessionID,
                offerID: offerID,
                success: bytesSent == totalSize,
                errorMessage: bytesSent == totalSize ? nil : "Unexpected EOF"
            )
            return
        }

        let nextBytesSent = bytesSent + UInt64(chunk.count)
        let isFinal = nextBytesSent >= totalSize

        connection.send(
            content: chunk,
            contentContext: isFinal ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else {
                    try? fileHandle.close()
                    connection.cancel()
                    return
                }
                if error != nil {
                    try? fileHandle.close()
                    self.finishOutboundStream(
                        streamID: streamID,
                        batchID: batchID,
                        sessionID: sessionID,
                        offerID: offerID,
                        success: false,
                        errorMessage: "Stream aborted"
                    )
                    return
                }

                self.recordOutboundProgress(batchID: batchID, offerID: offerID, bytesForOffer: nextBytesSent, forceEmit: isFinal)
                if isFinal {
                    try? fileHandle.close()
                    self.finishOutboundStream(
                        streamID: streamID,
                        batchID: batchID,
                        sessionID: sessionID,
                        offerID: offerID,
                        success: true,
                        errorMessage: nil
                    )
                } else {
                    self.streamFilePayload(
                        fileHandle,
                        bytesSent: nextBytesSent,
                        totalSize: totalSize,
                        streamID: streamID,
                        batchID: batchID,
                        sessionID: sessionID,
                        offerID: offerID,
                        on: connection
                    )
                }
            }
        )
    }

    private func isOutboundStreamCancelled(_ streamID: UUID) -> Bool {
        lock.lock()
        let cancelled = activeOutboundStreams[streamID]?.cancelled ?? true
        lock.unlock()
        return cancelled
    }

    private func recordOutboundProgress(batchID: UUID, offerID: String, bytesForOffer: UInt64, forceEmit: Bool) {
        var progressToEmit: TransferProgress?
        let now = Date()

        lock.lock()
        if var tracker = batchTrackers[batchID], !tracker.cancelled {
            tracker.bytesByOffer[offerID] = bytesForOffer
            if let jobID = tracker.parentJobID {
                batchTrackers[batchID] = tracker
                if var job = multiFileJobs[jobID], !job.cancelled {
                    let batchBytes = min(tracker.bytesByOffer.values.reduce(0, +), tracker.totalBytes)
                    if var active = job.activeFilesByBatchID[batchID] {
                        active.bytesTransferred = batchBytes
                        job.activeFilesByBatchID[batchID] = active
                    }
                    if forceEmit || now.timeIntervalSince(job.lastProgressAt) >= Self.progressThrottleInterval {
                        job.lastProgressAt = now
                        progressToEmit = makeMultiFileProgressLocked(job: job)
                    }
                    multiFileJobs[jobID] = job
                }
            } else {
                if forceEmit || now.timeIntervalSince(tracker.lastProgressAt) >= Self.progressThrottleInterval {
                    tracker.lastProgressAt = now
                    let aggregated = tracker.bytesByOffer.values.reduce(0, +)
                    progressToEmit = TransferProgress(
                        transferID: batchID,
                        direction: .upload,
                        filename: tracker.filename,
                        deviceName: tracker.deviceName,
                        bytesTransferred: min(aggregated, tracker.totalBytes),
                        totalBytes: tracker.totalBytes
                    )
                }
                batchTrackers[batchID] = tracker
            }
        }
        lock.unlock()

        if let progressToEmit {
            eventHandler?.serverDidUpdateTransferProgress(progressToEmit)
        }
    }

    private func finishOutboundStream(
        streamID: UUID,
        batchID: UUID,
        sessionID: UUID,
        offerID: String,
        success: Bool,
        errorMessage: String?
    ) {
        var streamConnection: NWConnection?
        var outcomeToEmit: TransferOutcome?
        var effects = ChildBatchCompletionEffects()

        lock.lock()
        if let stream = activeOutboundStreams.removeValue(forKey: streamID) {
            streamConnection = stream.connection
        }

        if var tracker = batchTrackers[batchID], !tracker.cancelled {
            tracker.targetSessions.remove(sessionID)
            if success {
                tracker.succeededCount += 1
            } else if let errorMessage {
                tracker.rejectedDevices.append(errorMessage)
            } else if tracker.parentJobID != nil {
                tracker.rejectedDevices.append("Transfer failed")
            }

            if tracker.targetSessions.isEmpty {
                batchTrackers.removeValue(forKey: batchID)
                if tracker.parentJobID != nil {
                    let reason = errorMessage ?? (tracker.rejectedDevices.isEmpty ? "Transfer failed" : tracker.rejectedDevices.joined(separator: "; "))
                    effects = handleChildBatchFinishedLocked(
                        batchID: batchID,
                        tracker: tracker,
                        success: success,
                        reason: reason
                    )
                } else {
                    let overallSuccess = tracker.succeededCount > 0
                    let message: String
                    if overallSuccess && tracker.rejectedDevices.isEmpty {
                        message = "Sent"
                    } else if overallSuccess {
                        message = "Sent with warnings (\(tracker.rejectedDevices.joined(separator: "; ")))"
                    } else {
                        message = tracker.rejectedDevices.isEmpty ? "Transfer failed" : tracker.rejectedDevices.joined(separator: "; ")
                    }
                    outcomeToEmit = TransferOutcome(
                        transferID: batchID,
                        direction: .upload,
                        filename: tracker.filename,
                        deviceName: tracker.deviceName,
                        success: overallSuccess,
                        message: message
                    )
                }
            } else {
                batchTrackers[batchID] = tracker
            }
        }
        lock.unlock()

        staging.markDownloadFinished(offerID: offerID)
        streamConnection?.cancel()

        emitChildBatchEffects(effects)
        if let outcomeToEmit {
            eventHandler?.serverDidFinishTransfer(outcomeToEmit)
        }
    }

    private func handleChildBatchFinishedLocked(
        batchID: UUID,
        tracker: OutboundBatchTracker,
        success: Bool,
        reason: String?
    ) -> ChildBatchCompletionEffects {
        guard let jobID = batchToJobID.removeValue(forKey: batchID),
              var job = multiFileJobs[jobID],
              !job.cancelled else {
            return ChildBatchCompletionEffects()
        }

        job.activeBatchOrder.removeAll { $0 == batchID }
        let active = job.activeFilesByBatchID.removeValue(forKey: batchID)

        let childCleanSuccess = success && tracker.rejectedDevices.isEmpty
        if childCleanSuccess {
            job.succeededFiles += 1
            job.completedBytes &+= active?.expectedBytes ?? 0
        } else {
            let failureReason = tracker.rejectedDevices.isEmpty
                ? (reason ?? "Transfer failed")
                : tracker.rejectedDevices.joined(separator: "; ")
            job.failedItems.append(
                FailedTransferItem(
                    url: active?.item.url,
                    filename: active?.item.filename ?? tracker.filename,
                    reason: failureReason
                )
            )
            let transferred = active?.bytesTransferred ?? 0
            let expected = active?.expectedBytes ?? 0
            job.completedBytes &+= transferred
            if expected > transferred {
                let delta = expected - transferred
                let available = job.totalBytes > job.completedBytes ? (job.totalBytes - job.completedBytes) : 0
                job.totalBytes -= min(available, delta)
            }
        }

        var effects = ChildBatchCompletionEffects()

        while !job.cancelled && job.activeBatchOrder.count < job.maxConcurrent && !job.pendingItems.isEmpty {
            let currentSessions = job.targetSessionIDs.compactMap { sessions[$0] }
            if currentSessions.isEmpty {
                for item in job.pendingItems {
                    job.failedItems.append(
                        FailedTransferItem(
                            url: item.url,
                            filename: item.filename,
                            reason: "Device disconnected"
                        )
                    )
                    let pendingExpected = item.size &* UInt64(job.initialTargetCount)
                    let available = job.totalBytes > job.completedBytes ? (job.totalBytes - job.completedBytes) : 0
                    job.totalBytes -= min(available, pendingExpected)
                }
                job.pendingItems.removeAll()
                break
            }

            let nextItem = job.pendingItems.removeFirst()
            if currentSessions.count != job.initialTargetCount {
                let oldExpected = nextItem.size &* UInt64(job.initialTargetCount)
                let newExpected = nextItem.size &* UInt64(currentSessions.count)
                if oldExpected > newExpected {
                    let reduction = oldExpected - newExpected
                    let available = job.totalBytes > job.completedBytes ? (job.totalBytes - job.completedBytes) : 0
                    job.totalBytes -= min(available, reduction)
                } else if newExpected > oldExpected {
                    job.totalBytes &+= (newExpected - oldExpected)
                }
            }

            let currentIDs = Set(currentSessions.map(\.id))
            let nextExpectedBytes = nextItem.size &* UInt64(currentSessions.count)
            let batch = staging.stage(
                kind: .file,
                payload: .file(
                    url: nextItem.url,
                    filename: nextItem.filename,
                    mime: nextItem.mime,
                    size: nextItem.size,
                    deleteAfterCompletion: false
                ),
                targetSessionIDs: currentIDs
            )
            let nextTracker = OutboundBatchTracker(
                batchID: batch.batchID,
                parentJobID: jobID,
                filename: batch.filename,
                deviceName: job.deviceName,
                totalBytes: nextExpectedBytes,
                targetSessions: currentIDs,
                bytesByOffer: [:],
                rejectedDevices: [],
                succeededCount: 0,
                cancelled: false,
                lastProgressAt: .distantPast
            )
            batchTrackers[batch.batchID] = nextTracker
            batchToJobID[batch.batchID] = jobID
            job.activeBatchOrder.append(batch.batchID)
            job.activeFilesByBatchID[batch.batchID] = ActiveJobFile(
                item: nextItem,
                batchID: batch.batchID,
                expectedBytes: nextExpectedBytes,
                bytesTransferred: 0
            )
            appendWebSocketOffers(from: batch, sessions: currentSessions, into: &effects.wsOffersToSend)
        }

        if job.activeBatchOrder.isEmpty && job.pendingItems.isEmpty {
            multiFileJobs.removeValue(forKey: jobID)
            let overallSuccess = job.succeededFiles > 0 && job.failedItems.isEmpty
            let message: String
            if overallSuccess {
                message = "Sent"
            } else if job.succeededFiles > 0 {
                message = "Sent \(job.succeededFiles) of \(job.totalFiles) files (\(job.failedItems.count) failed)"
            } else {
                let joined = job.failedItems.map { "\($0.filename): \($0.reason)" }.joined(separator: "; ")
                message = joined.isEmpty ? "Transfer failed" : joined
            }
            effects.outcomeToEmit = TransferOutcome(
                transferID: jobID,
                direction: .upload,
                filename: job.summaryFilename,
                deviceName: job.deviceName,
                success: overallSuccess,
                message: message,
                totalFiles: job.totalFiles,
                succeededFiles: job.succeededFiles,
                failedItems: job.failedItems,
                targetSessionIDs: job.targetSessionIDs,
                cancelled: false
            )
        } else {
            job.lastProgressAt = Date()
            multiFileJobs[jobID] = job
            effects.progressToEmit = makeMultiFileProgressLocked(job: job)
        }

        return effects
    }

    private func makeMultiFileProgressLocked(job: OutboundMultiFileJob) -> TransferProgress {
        let activeSum = job.activeFilesByBatchID.values.reduce(UInt64(0)) { $0 &+ $1.bytesTransferred }
        let bytesTransferred = min(job.completedBytes &+ activeSum, job.totalBytes)
        let activeFiles: [ActiveFileProgress] = job.activeBatchOrder.compactMap { batchID in
            guard let active = job.activeFilesByBatchID[batchID] else { return nil }
            return ActiveFileProgress(
                id: batchID,
                filename: active.item.filename,
                bytesTransferred: active.bytesTransferred,
                totalBytes: active.expectedBytes
            )
        }
        return TransferProgress(
            transferID: job.jobID,
            direction: .upload,
            filename: job.summaryFilename,
            deviceName: job.deviceName,
            bytesTransferred: bytesTransferred,
            totalBytes: job.totalBytes,
            totalFiles: job.totalFiles,
            completedFiles: job.succeededFiles,
            failedFiles: job.failedItems.count,
            activeFiles: activeFiles
        )
    }

    private func appendWebSocketOffers(
        from batch: StagedOfferBatch,
        sessions: [WebSocketSession],
        into offers: inout [PendingWebSocketOffer]
    ) {
        for session in sessions {
            guard let offerID = batch.offersBySession[session.id] else { continue }
            let message: [String: Any] = [
                "type": batch.kind.rawValue,
                "id": offerID,
                "filename": batch.filename,
                "mime": batch.mime,
                "size": batch.size
            ]
            if let json = Self.jsonString(from: message) {
                offers.append(PendingWebSocketOffer(connection: session.connection, jsonPayload: Data(json.utf8)))
            }
        }
    }

    private func sendPendingWebSocketOffers(_ offers: [PendingWebSocketOffer]) {
        for offer in offers {
            sendWebSocketFrame(opcode: 0x1, payload: offer.jsonPayload, on: offer.connection)
        }
    }

    private func emitChildBatchEffects(_ effects: ChildBatchCompletionEffects) {
        sendPendingWebSocketOffers(effects.wsOffersToSend)
        if let progress = effects.progressToEmit {
            eventHandler?.serverDidUpdateTransferProgress(progress)
        }
        if let outcome = effects.outcomeToEmit {
            eventHandler?.serverDidFinishTransfer(outcome)
        }
    }

    // MARK: - POST /clip

    private func handleClipUpload(_ request: ParsedHTTPRequest, on connection: NWConnection) {
        guard let lengthHeader = request.headers["content-length"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let contentLength = UInt64(lengthHeader) else {
            sendJSONError(on: connection, status: "411 Length Required", jsonObject: ["error": "length_required"])
            return
        }

        let (requiredBytes, overflow) = contentLength.addingReportingOverflow(Self.headroomBytes)
        let safeRequired = overflow ? UInt64.max : requiredBytes

        if let available = config.availableDownloadBytes(), available < safeRequired {
            sendJSONError(
                on: connection,
                status: "507 Insufficient Storage",
                jsonObject: [
                    "error": "insufficient_space",
                    "available_bytes": available,
                    "required_bytes": safeRequired
                ]
            )
            return
        }

        let rawFilename = request.headers["x-filename"] ?? ""
        let decodedFilenameRaw = (rawFilename.removingPercentEncoding ?? rawFilename)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedFilename: String? = decodedFilenameRaw.isEmpty ? nil : decodedFilenameRaw

        let rawDeviceName = request.headers["x-device-name"] ?? ""
        let decodedDeviceName = (rawDeviceName.removingPercentEncoding ?? rawDeviceName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = decodedDeviceName.isEmpty ? "Android" : decodedDeviceName

        let contentType = request.headers["content-type"] ?? "application/octet-stream"
        let displayFilename = decodedFilename.map { TailClipConfig.sanitizeFilename($0) } ?? "Clipboard item"

        do {
            try config.ensureDirectories()
        } catch {
            sendJSONError(on: connection, status: "500 Internal Server Error", jsonObject: ["error": "storage_unavailable"])
            return
        }

        let uploadID = UUID()
        let tempURL = config.downloadsDirectory
            .appendingPathComponent(".tmp-\(uploadID.uuidString.lowercased())", isDirectory: false)

        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        guard let fileHandle = try? FileHandle(forWritingTo: tempURL) else {
            try? FileManager.default.removeItem(at: tempURL)
            sendJSONError(on: connection, status: "500 Internal Server Error", jsonObject: ["error": "temp_file_failed"])
            return
        }

        let activeUpload = ActiveInboundUpload(
            uploadID: uploadID,
            connection: connection,
            tempURL: tempURL,
            fileHandle: fileHandle,
            cancelled: false
        )

        lock.lock()
        activeInboundUploads[uploadID] = activeUpload
        lock.unlock()

        let expectHeader = request.headers["expect"]?.lowercased() ?? ""
        if expectHeader.contains("100-continue") {
            let continuePacket = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
            connection.send(content: continuePacket, completion: .contentProcessed { [weak self] error in
                guard let self else {
                    try? fileHandle.close()
                    try? FileManager.default.removeItem(at: tempURL)
                    connection.cancel()
                    return
                }
                if error != nil {
                    self.abortInboundUpload(uploadID: uploadID, filename: displayFilename, deviceName: deviceName, message: "Upload cancelled")
                    return
                }
                self.beginReceivingUploadBody(
                    uploadID: uploadID,
                    initialRemainder: request.remainder,
                    contentLength: contentLength,
                    contentType: contentType,
                    decodedFilename: decodedFilename,
                    displayFilename: displayFilename,
                    deviceName: deviceName,
                    fileHandle: fileHandle,
                    tempURL: tempURL,
                    on: connection
                )
            })
        } else {
            beginReceivingUploadBody(
                uploadID: uploadID,
                initialRemainder: request.remainder,
                contentLength: contentLength,
                contentType: contentType,
                decodedFilename: decodedFilename,
                displayFilename: displayFilename,
                deviceName: deviceName,
                fileHandle: fileHandle,
                tempURL: tempURL,
                on: connection
            )
        }
    }

    private func beginReceivingUploadBody(
        uploadID: UUID,
        initialRemainder: Data,
        contentLength: UInt64,
        contentType: String,
        decodedFilename: String?,
        displayFilename: String,
        deviceName: String,
        fileHandle: FileHandle,
        tempURL: URL,
        on connection: NWConnection
    ) {
        var receivedBytes: UInt64 = 0

        if !initialRemainder.isEmpty && contentLength > 0 {
            let takeCount = Int(min(UInt64(initialRemainder.count), contentLength))
            let slice = initialRemainder.prefix(takeCount)
            do {
                try fileHandle.write(contentsOf: slice)
                receivedBytes = UInt64(takeCount)
            } catch {
                abortInboundUpload(uploadID: uploadID, filename: displayFilename, deviceName: deviceName, message: "Disk write failed")
                return
            }
        }

        if receivedBytes >= contentLength {
            completeInboundUpload(
                uploadID: uploadID,
                contentLength: contentLength,
                contentType: contentType,
                decodedFilename: decodedFilename,
                displayFilename: displayFilename,
                deviceName: deviceName,
                fileHandle: fileHandle,
                tempURL: tempURL,
                on: connection
            )
            return
        }

        receiveNextUploadChunk(
            uploadID: uploadID,
            receivedBytes: receivedBytes,
            contentLength: contentLength,
            contentType: contentType,
            decodedFilename: decodedFilename,
            displayFilename: displayFilename,
            deviceName: deviceName,
            fileHandle: fileHandle,
            tempURL: tempURL,
            lastProgressAt: .distantPast,
            on: connection
        )
    }

    private func receiveNextUploadChunk(
        uploadID: UUID,
        receivedBytes: UInt64,
        contentLength: UInt64,
        contentType: String,
        decodedFilename: String?,
        displayFilename: String,
        deviceName: String,
        fileHandle: FileHandle,
        tempURL: URL,
        lastProgressAt: Date,
        on connection: NWConnection
    ) {
        if isInboundUploadCancelled(uploadID) {
            abortInboundUpload(uploadID: uploadID, filename: displayFilename, deviceName: deviceName, message: "Cancelled")
            return
        }

        let remaining = contentLength - receivedBytes
        let maxToRead = Int(min(UInt64(Self.chunkSize), remaining))

        connection.receive(minimumIncompleteLength: 1, maximumLength: maxToRead) { [weak self] data, _, isComplete, error in
            guard let self else {
                try? fileHandle.close()
                try? FileManager.default.removeItem(at: tempURL)
                connection.cancel()
                return
            }

            if self.isInboundUploadCancelled(uploadID) {
                self.abortInboundUpload(uploadID: uploadID, filename: displayFilename, deviceName: deviceName, message: "Cancelled")
                return
            }

            if let data, !data.isEmpty {
                let toWriteCount = Int(min(UInt64(data.count), remaining))
                let slice = data.prefix(toWriteCount)
                do {
                    try fileHandle.write(contentsOf: slice)
                } catch {
                    self.abortInboundUpload(uploadID: uploadID, filename: displayFilename, deviceName: deviceName, message: "Disk write failed")
                    return
                }

                let newTotal = receivedBytes + UInt64(toWriteCount)
                let now = Date()
                var nextProgressAt = lastProgressAt
                if newTotal == contentLength || now.timeIntervalSince(lastProgressAt) >= Self.progressThrottleInterval {
                    nextProgressAt = now
                    self.eventHandler?.serverDidUpdateTransferProgress(
                        TransferProgress(
                            transferID: uploadID,
                            direction: .download,
                            filename: displayFilename,
                            deviceName: deviceName,
                            bytesTransferred: newTotal,
                            totalBytes: contentLength
                        )
                    )
                }

                if newTotal >= contentLength {
                    self.completeInboundUpload(
                        uploadID: uploadID,
                        contentLength: contentLength,
                        contentType: contentType,
                        decodedFilename: decodedFilename,
                        displayFilename: displayFilename,
                        deviceName: deviceName,
                        fileHandle: fileHandle,
                        tempURL: tempURL,
                        on: connection
                    )
                    return
                }

                if isComplete || error != nil {
                    self.abortInboundUpload(uploadID: uploadID, filename: displayFilename, deviceName: deviceName, message: "Upload interrupted")
                    return
                }

                self.receiveNextUploadChunk(
                    uploadID: uploadID,
                    receivedBytes: newTotal,
                    contentLength: contentLength,
                    contentType: contentType,
                    decodedFilename: decodedFilename,
                    displayFilename: displayFilename,
                    deviceName: deviceName,
                    fileHandle: fileHandle,
                    tempURL: tempURL,
                    lastProgressAt: nextProgressAt,
                    on: connection
                )
                return
            }

            self.abortInboundUpload(uploadID: uploadID, filename: displayFilename, deviceName: deviceName, message: "Upload interrupted")
        }
    }

    private func isInboundUploadCancelled(_ uploadID: UUID) -> Bool {
        lock.lock()
        let cancelled = activeInboundUploads[uploadID]?.cancelled ?? true
        lock.unlock()
        return cancelled
    }

    private func abortInboundUpload(uploadID: UUID, filename: String, deviceName: String, message: String) {
        lock.lock()
        let upload = activeInboundUploads.removeValue(forKey: uploadID)
        lock.unlock()

        if let upload {
            try? upload.fileHandle?.close()
            try? FileManager.default.removeItem(at: upload.tempURL)
            upload.connection.cancel()
        }

        eventHandler?.serverDidFinishTransfer(
            TransferOutcome(
                transferID: uploadID,
                direction: .download,
                filename: filename,
                deviceName: deviceName,
                success: false,
                message: message
            )
        )
    }

    private func completeInboundUpload(
        uploadID: UUID,
        contentLength: UInt64,
        contentType: String,
        decodedFilename: String?,
        displayFilename: String,
        deviceName: String,
        fileHandle: FileHandle,
        tempURL: URL,
        on connection: NWConnection
    ) {
        lock.lock()
        activeInboundUploads.removeValue(forKey: uploadID)
        lock.unlock()

        try? fileHandle.synchronize()
        try? fileHandle.close()

        let baseMime = contentType
            .split(separator: ";")
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? "application/octet-stream"

        var outcomeMessage = "Received"
        do {
            if baseMime == "text/plain", decodedFilename == nil, contentLength <= Self.maxTextClipBytes {
                let data = try Data(contentsOf: tempURL)
                try? FileManager.default.removeItem(at: tempURL)
                let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                let digest = SHA256.hash(data: Data(text.utf8))
                let sha256 = digest.map { String(format: "%02x", $0) }.joined()
                eventHandler?.serverDidReceiveClip(.text(text: text, sha256: sha256, deviceName: deviceName))
            } else if baseMime.hasPrefix("image/") {
                let targetName = decodedFilename.map { TailClipConfig.sanitizeFilename($0) }
                    ?? Self.timestampedImageName(forMime: baseMime)
                let destinationURL = config.uniqueDownloadURL(for: targetName)
                try FileManager.default.moveItem(at: tempURL, to: destinationURL)
                let data = try Data(contentsOf: destinationURL)
                let savedName = destinationURL.lastPathComponent
                outcomeMessage = "Saved \(savedName)"
                eventHandler?.serverDidReceiveClip(
                    .image(
                        savedURL: destinationURL,
                        data: data,
                        mime: baseMime,
                        filename: savedName,
                        deviceName: deviceName
                    )
                )
            } else {
                let targetName = TailClipConfig.sanitizeFilename(decodedFilename ?? "clip.bin")
                let destinationURL = config.uniqueDownloadURL(for: targetName)
                try FileManager.default.moveItem(at: tempURL, to: destinationURL)
                let savedName = destinationURL.lastPathComponent
                outcomeMessage = "Saved \(savedName)"
                eventHandler?.serverDidReceiveClip(
                    .file(
                        savedURL: destinationURL,
                        filename: savedName,
                        mime: baseMime,
                        size: contentLength,
                        deviceName: deviceName
                    )
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            sendJSONError(on: connection, status: "500 Internal Server Error", jsonObject: ["error": "save_failed"])
            eventHandler?.serverDidFinishTransfer(
                TransferOutcome(
                    transferID: uploadID,
                    direction: .download,
                    filename: displayFilename,
                    deviceName: deviceName,
                    success: false,
                    message: "Failed to save clip"
                )
            )
            return
        }

        let responseObj: [String: Any] = [
            "status": "ok",
            "bytes": contentLength
        ]
        if let body = try? JSONSerialization.data(withJSONObject: responseObj, options: []) {
            sendHTTPResponse(on: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: body)
        } else {
            connection.cancel()
        }

        eventHandler?.serverDidFinishTransfer(
            TransferOutcome(
                transferID: uploadID,
                direction: .download,
                filename: displayFilename,
                deviceName: deviceName,
                success: true,
                message: outcomeMessage
            )
        )
    }

    // MARK: - HTTP Response Helpers

    private func sendJSONError(on connection: NWConnection, status: String, jsonObject: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: jsonObject, options: [])) ?? Data("{}".utf8)
        sendHTTPResponse(on: connection, status: status, contentType: "application/json; charset=utf-8", body: body)
    }

    private func sendHTTPResponse(
        on connection: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        extraHeaders: [(String, String)] = []
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        for (key, value) in extraHeaders {
            header += "\(key): \(value)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        var packet = Data(header.utf8)
        packet.append(body)

        connection.send(
            content: packet,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { _ in
                connection.cancel()
            }
        )
    }

    private static func jsonString(from object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func timestampedImageName(forMime mime: String) -> String {
        let lower = mime.lowercased()
        let ext: String
        if lower.contains("jpeg") || lower.contains("jpg") {
            ext = "jpg"
        } else if lower.contains("webp") {
            ext = "webp"
        } else if lower.contains("gif") {
            ext = "gif"
        } else if lower.contains("heic") {
            ext = "heic"
        } else if lower.contains("tiff") {
            ext = "tiff"
        } else {
            ext = "png"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "image-\(formatter.string(from: Date())).\(ext)"
    }

    private static func rfc5987Encode(_ value: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var out = ""
        for byte in value.utf8 {
            let isUnreserved =
                (byte >= 0x41 && byte <= 0x5A) ||
                (byte >= 0x61 && byte <= 0x7A) ||
                (byte >= 0x30 && byte <= 0x39) ||
                byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(Character(UnicodeScalar(hex[Int(byte >> 4)])))
                out.append(Character(UnicodeScalar(hex[Int(byte & 0x0F)])))
            }
        }
        return out
    }
}
