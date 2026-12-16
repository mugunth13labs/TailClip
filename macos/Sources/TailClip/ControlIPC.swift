import Foundation
import Darwin

enum ControlIPCError: Error, LocalizedError {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case connectFailed(Int32)
    case invalidResponse
    case writeFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "Unix socket path exceeds sun_path limit: \(path)"
        case .socketCreationFailed(let code):
            return "Failed to create Unix socket (errno \(code))"
        case .bindFailed(let code):
            return "Failed to bind Unix socket (errno \(code))"
        case .listenFailed(let code):
            return "Failed to listen on Unix socket (errno \(code))"
        case .connectFailed(let code):
            return "Failed to connect to control socket (errno \(code))"
        case .invalidResponse:
            return "Invalid response received from control socket"
        case .writeFailed(let code):
            return "Failed to write to control socket (errno \(code))"
        }
    }
}

struct ControlRequest: Codable, Sendable, Equatable {
    let command: String
    let rotate: Bool?
    let pluginID: String?
    let device: String?
    let channel: PluginChannel?

    enum CodingKeys: String, CodingKey {
        case command
        case rotate
        case pluginID = "plugin_id"
        case device
        case channel
    }

    init(
        command: String,
        rotate: Bool? = nil,
        pluginID: String? = nil,
        device: String? = nil,
        channel: PluginChannel? = nil
    ) {
        self.command = command
        self.rotate = rotate
        self.pluginID = pluginID
        self.device = device
        self.channel = channel
    }
}

struct ControlResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let paused: Bool
    let host: String
    let bind: String?
    let port: UInt16
    let pairingURI: String?
    let clients: [ConnectedClientInfo]
    let memoryBytes: UInt64?
    let plugins: [PluginStatusSummary]?
    let mounts: [PluginMountState]?
    let message: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case paused
        case host
        case bind
        case port
        case pairingURI = "pairing_uri"
        case clients
        case memoryBytes = "memory_bytes"
        case plugins
        case mounts
        case message
        case error
    }

    init(
        ok: Bool,
        paused: Bool = false,
        host: String = "",
        bind: String? = nil,
        port: UInt16 = 9913,
        pairingURI: String? = nil,
        clients: [ConnectedClientInfo] = [],
        memoryBytes: UInt64? = nil,
        plugins: [PluginStatusSummary]? = nil,
        mounts: [PluginMountState]? = nil,
        message: String? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.paused = paused
        self.host = host
        self.bind = bind
        self.port = port
        self.pairingURI = pairingURI
        self.clients = clients
        self.memoryBytes = memoryBytes
        self.plugins = plugins
        self.mounts = mounts
        self.message = message
        self.error = error
    }
}

final class ControlIPCServer: @unchecked Sendable {
    private let socketURL: URL
    private let handler: @Sendable (ControlRequest) async -> ControlResponse
    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.mugunth13labs.tailclip.control-ipc", qos: .userInitiated)
    private var serverFD: Int32 = -1
    private var running = false

    init(socketURL: URL, handler: @escaping @Sendable (ControlRequest) async -> ControlResponse) {
        self.socketURL = socketURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() throws {
        lock.lock()
        guard !running else {
            lock.unlock()
            return
        }
        lock.unlock()

        let parentDir = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let path = socketURL.path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8Path = Array(path.utf8)
        guard utf8Path.count < maxPathLen else {
            throw ControlIPCError.socketPathTooLong(path)
        }

        _ = unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ControlIPCError.socketCreationFailed(errno)
        }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxPathLen) { cPtr in
                for i in 0..<utf8Path.count {
                    cPtr[i] = CChar(bitPattern: utf8Path[i])
                }
                cPtr[utf8Path.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + utf8Path.count + 1)
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, addrLen)
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw ControlIPCError.bindFailed(err)
        }

        _ = chmod(path, S_IRUSR | S_IWUSR)

        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            _ = unlink(path)
            throw ControlIPCError.listenFailed(err)
        }

        lock.lock()
        serverFD = fd
        running = true
        lock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        lock.lock()
        let fd = serverFD
        let wasRunning = running
        serverFD = -1
        running = false
        lock.unlock()

        if fd >= 0 {
            _ = shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if wasRunning {
            _ = unlink(socketURL.path)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            lock.lock()
            let stillRunning = running && serverFD == listenFD
            lock.unlock()
            if !stillRunning { break }

            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }

            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            var one: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let handler = self.handler
            Task.detached {
                await Self.handleClient(fd: clientFD, handler: handler)
            }
        }
    }

    private static func handleClient(fd: Int32, handler: @Sendable (ControlRequest) async -> ControlResponse) async {
        defer { close(fd) }

        guard let lineData = readLine(from: fd, maxBytes: 64 * 1024) else {
            return
        }

        let response: ControlResponse
        do {
            let request = try JSONDecoder().decode(ControlRequest.self, from: lineData)
            response = await handler(request)
        } catch {
            response = ControlResponse(ok: false, error: "invalid_request: \(error.localizedDescription)")
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if var encoded = try? encoder.encode(response) {
            encoded.append(0x0A)
            _ = writeAll(encoded, to: fd)
        }
    }

    fileprivate static func readLine(from fd: Int32, maxBytes: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < maxBytes {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 {
                break
            }
            if let newlineIdx = buffer[0..<n].firstIndex(of: 0x0A) {
                data.append(contentsOf: buffer[0..<newlineIdx])
                return data
            }
            data.append(contentsOf: buffer[0..<n])
        }
        return data.isEmpty ? nil : data
    }

    fileprivate static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        var total = 0
        let count = data.count
        while total < count {
            let written = data.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return send(fd, base.advanced(by: total), count - total, 0)
            }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            total += written
        }
        return true
    }
}

enum ControlIPCClient {
    static func send(_ request: ControlRequest, to socketURL: URL, timeout: TimeInterval = 2.0) throws -> ControlResponse {
        let path = socketURL.path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8Path = Array(path.utf8)
        guard utf8Path.count < maxPathLen else {
            throw ControlIPCError.socketPathTooLong(path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ControlIPCError.socketCreationFailed(errno)
        }
        defer { close(fd) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let clampedTimeout = max(0.1, timeout)
        let secs = Int(clampedTimeout)
        let usecs = Int32((clampedTimeout - Double(secs)) * 1_000_000)
        var tv = timeval(tv_sec: secs, tv_usec: usecs)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxPathLen) { cPtr in
                for i in 0..<utf8Path.count {
                    cPtr[i] = CChar(bitPattern: utf8Path[i])
                }
                cPtr[utf8Path.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + utf8Path.count + 1)
        let connResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, addrLen)
            }
        }
        guard connResult == 0 else {
            throw ControlIPCError.connectFailed(errno)
        }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        guard ControlIPCServer.writeAll(payload, to: fd) else {
            throw ControlIPCError.writeFailed(errno)
        }

        guard let responseData = ControlIPCServer.readLine(from: fd, maxBytes: 1024 * 1024) else {
            throw ControlIPCError.invalidResponse
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ControlResponse.self, from: responseData)
    }
}
