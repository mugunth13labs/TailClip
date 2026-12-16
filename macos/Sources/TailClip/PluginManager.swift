import Darwin
import Foundation

enum PluginManagerError: Error, LocalizedError {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case pluginNotConnected(String)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "Plugin socket path exceeds sun_path limit: \(path)"
        case .socketCreationFailed(let code):
            return "Failed to create plugin Unix socket (errno \(code))"
        case .bindFailed(let code):
            return "Failed to bind plugin Unix socket (errno \(code))"
        case .listenFailed(let code):
            return "Failed to listen on plugin Unix socket (errno \(code))"
        case .pluginNotConnected(let id):
            return "Plugin '\(id)' is not connected"
        }
    }
}

final class PluginManager: @unchecked Sendable {
    private final class PluginConnection: @unchecked Sendable {
        let id = UUID()
        let fd: Int32
        var pluginID: String?
        var version: String?
        private let writeLock = NSLock()
        private var closed = false

        init(fd: Int32) {
            self.fd = fd
        }

        func send(_ message: PluginIPCMessage) -> Bool {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard var payload = try? encoder.encode(message) else {
                return false
            }
            payload.append(0x0A)

            writeLock.lock()
            defer { writeLock.unlock() }
            guard !closed else { return false }

            var total = 0
            let count = payload.count
            while total < count {
                let written = payload.withUnsafeBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return Darwin.send(fd, base.advanced(by: total), count - total, 0)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 {
                    return false
                }
                total += written
            }
            return true
        }

        func close() {
            writeLock.lock()
            let shouldClose = !closed
            closed = true
            writeLock.unlock()
            if shouldClose {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }
    }

    private let homeDirectory: URL
    private let tokenFileURL: URL
    let socketURL: URL
    let installer: PluginInstaller
    private let sidebarBridge: FinderSidebarBridge

    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.mugunth13labs.tailclip.plugin-ipc-accept", qos: .utility)
    private let ioQueue = DispatchQueue(label: "com.mugunth13labs.tailclip.plugin-ipc-io", qos: .utility, attributes: .concurrent)

    private var serverFD: Int32 = -1
    private var running = false
    private var stopping = false

    private var disabledPlugins: Set<String> = []
    private var installedCache: [String: (manifest: PluginManifest, record: InstalledPluginRecord)] = [:]
    private var registryCache: [String: PluginRegistryEntry] = [:]
    private var processes: [String: Process] = [:]
    private var connectionsByID: [UUID: PluginConnection] = [:]
    private var connectionsByPluginID: [String: PluginConnection] = [:]
    private var connectedClients: [UUID: ConnectedClientInfo] = [:]
    private var mountStatesByDeviceID: [UUID: PluginMountState] = [:]
    private var pendingActions: [String: CheckedContinuation<(ok: Bool, error: String?), Never>] = [:]

    var onStateChanged: (@Sendable () -> Void)?

    init(
        homeDirectory: URL,
        pluginsDirectory: URL,
        socketURL: URL,
        tokenFileURL: URL,
        installer: PluginInstaller? = nil,
        sidebarBridge: FinderSidebarBridge = FinderSidebarBridge()
    ) {
        self.homeDirectory = homeDirectory
        self.socketURL = socketURL
        self.tokenFileURL = tokenFileURL
        self.installer = installer ?? PluginInstaller(pluginsDirectory: pluginsDirectory)
        self.sidebarBridge = sidebarBridge
    }

    convenience init(
        config: TailClipConfig,
        installer: PluginInstaller? = nil,
        sidebarBridge: FinderSidebarBridge = FinderSidebarBridge()
    ) {
        self.init(
            homeDirectory: config.homeDirectory,
            pluginsDirectory: config.pluginsDirectory,
            socketURL: config.pluginSocketURL,
            tokenFileURL: config.tokenFileURL,
            installer: installer,
            sidebarBridge: sidebarBridge
        )
        self.disabledPlugins = Set(config.disabledPlugins)
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    func start(disabledPlugins: Set<String>? = nil) throws {
        lock.lock()
        if let disabledPlugins {
            self.disabledPlugins = disabledPlugins
        }
        guard !running else {
            lock.unlock()
            return
        }
        stopping = false
        lock.unlock()

        try startSocketServer()
        sidebarBridge.applyRootFolderIcon()
        rescanAndSyncPlugins()
    }

    func stop() {
        lock.lock()
        stopping = true
        let fd = serverFD
        let wasRunning = running
        serverFD = -1
        running = false

        let activeConnections = Array(connectionsByID.values)
        connectionsByID.removeAll()
        connectionsByPluginID.removeAll()

        let activeProcesses = Array(processes.values)
        processes.removeAll()

        let activeMounts = Array(mountStatesByDeviceID.values)
        mountStatesByDeviceID.removeAll()

        let pending = Array(pendingActions.values)
        pendingActions.removeAll()
        lock.unlock()

        for continuation in pending {
            continuation.resume(returning: (false, "plugin_manager_stopped"))
        }

        for conn in activeConnections {
            _ = conn.send(.shutdown)
            conn.close()
        }

        for process in activeProcesses where process.isRunning {
            process.terminate()
        }

        for mount in activeMounts {
            if let path = mount.mountPath, !path.isEmpty {
                sidebarBridge.removeSidebarFavorite(for: URL(fileURLWithPath: path, isDirectory: true))
            }
        }

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if wasRunning {
            _ = unlink(socketURL.path)
        }
    }

    // MARK: - Plugin Discovery, Spawn & Management

    func syncPlugins(disabledPlugins: Set<String>) {
        lock.lock()
        self.disabledPlugins = disabledPlugins
        lock.unlock()
        rescanAndSyncPlugins()
    }

    func rescanAndSyncPlugins() {
        let installed = installer.listInstalled()
        var newCache: [String: (manifest: PluginManifest, record: InstalledPluginRecord)] = [:]
        for item in installed {
            newCache[item.manifest.id] = item
        }

        lock.lock()
        let isRunning = running && !stopping
        let currentDisabled = disabledPlugins
        installedCache = newCache
        let runningIDs = Set(processes.keys)
        lock.unlock()

        guard isRunning else {
            notifyStateChanged()
            return
        }

        // Stop any running plugins that were uninstalled or disabled.
        for id in runningIDs {
            if newCache[id] == nil || currentDisabled.contains(id) {
                stopPlugin(id: id)
            }
        }

        // Start any enabled installed plugins that aren't currently running.
        for (id, _) in newCache where !currentDisabled.contains(id) {
            spawnPluginIfNeeded(id: id)
        }

        notifyStateChanged()
    }

    func spawnPluginIfNeeded(id: String) {
        lock.lock()
        if stopping || !running || disabledPlugins.contains(id) {
            lock.unlock()
            return
        }
        if let existing = processes[id], existing.isRunning {
            lock.unlock()
            return
        }
        lock.unlock()

        let verified: (manifest: PluginManifest, record: InstalledPluginRecord, executableURL: URL)
        do {
            verified = try installer.verifyInstalledBinary(id: id)
        } catch {
            fputs("TailClip plugin '\(id)' failed verification before spawn: \(error)\n", stderr)
            return
        }

        let process = Process()
        process.executableURL = verified.executableURL
        process.currentDirectoryURL = verified.executableURL.deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        env["TAILCLIP_PLUGIN_SOCK"] = socketURL.path
        env["TAILCLIP_HOME"] = homeDirectory.path
        env["TAILCLIP_TOKEN_PATH"] = tokenFileURL.path
        process.environment = env

        process.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            self.handlePluginProcessTerminated(id: id, process: terminated)
        }

        do {
            try process.run()
        } catch {
            fputs("TailClip failed to spawn plugin '\(id)': \(error)\n", stderr)
            return
        }

        lock.lock()
        processes[id] = process
        installedCache[id] = (verified.manifest, verified.record)
        lock.unlock()

        notifyStateChanged()
    }

    func stopPlugin(id: String) {
        lock.lock()
        let process = processes.removeValue(forKey: id)
        let conn = connectionsByPluginID.removeValue(forKey: id)
        let mountsToRemove = mountStatesByDeviceID.values.filter { $0.pluginID == id }
        for mount in mountsToRemove {
            mountStatesByDeviceID.removeValue(forKey: mount.deviceID)
        }
        lock.unlock()

        if let conn {
            _ = conn.send(.shutdown)
            conn.close()
        }

        if let process, process.isRunning {
            process.terminate()
        }

        for mount in mountsToRemove {
            if let path = mount.mountPath, !path.isEmpty {
                sidebarBridge.removeSidebarFavorite(for: URL(fileURLWithPath: path, isDirectory: true))
            }
        }

        notifyStateChanged()
    }

    private func handlePluginProcessTerminated(id: String, process: Process) {
        lock.lock()
        let isCurrent = processes[id] === process
        if isCurrent {
            processes.removeValue(forKey: id)
        }
        let shouldNotify = isCurrent
        lock.unlock()

        if shouldNotify {
            notifyStateChanged()
        }
    }

    // MARK: - Registry, Install & Uninstall

    @discardableResult
    func refreshRegistry(channel: PluginChannel) async throws -> PluginRegistry {
        let registry = try await installer.fetchRegistry(channel: channel)
        var map: [String: PluginRegistryEntry] = [:]
        for entry in registry.plugins {
            map[entry.id] = entry
        }
        lock.lock()
        registryCache = map
        lock.unlock()
        notifyStateChanged()
        return registry
    }

    func installPlugin(id: String, channel: PluginChannel, disabledPlugins: Set<String>) async throws -> InstalledPluginRecord {
        stopPlugin(id: id)
        let record = try await installer.install(pluginID: id, channel: channel)
        syncPlugins(disabledPlugins: disabledPlugins)
        return record
    }

    func uninstallPlugin(id: String) throws {
        stopPlugin(id: id)
        try installer.uninstall(pluginID: id)
        rescanAndSyncPlugins()
    }

    // MARK: - Device Lifecycle Broadcasts

    func updateConnectedClients(_ clients: [ConnectedClientInfo]) {
        let nextByID = Dictionary(uniqueKeysWithValues: clients.map { ($0.id, $0) })

        var connected: [ConnectedClientInfo] = []
        var updated: [ConnectedClientInfo] = []
        var disconnectedIDs: [UUID] = []
        var removedMounts: [PluginMountState] = []

        lock.lock()
        let previousByID = connectedClients
        connectedClients = nextByID

        for (id, client) in nextByID {
            if let prev = previousByID[id] {
                if prev != client {
                    updated.append(client)
                }
            } else {
                connected.append(client)
            }
        }
        for id in previousByID.keys where nextByID[id] == nil {
            disconnectedIDs.append(id)
            if let removedMount = mountStatesByDeviceID.removeValue(forKey: id) {
                removedMounts.append(removedMount)
            }
        }
        let activeConnections = Array(connectionsByPluginID.values)
        lock.unlock()

        for mount in removedMounts {
            if let path = mount.mountPath, !path.isEmpty {
                sidebarBridge.removeSidebarFavorite(for: URL(fileURLWithPath: path, isDirectory: true))
            }
        }

        for conn in activeConnections {
            for device in connected {
                _ = conn.send(.deviceConnected(device: device))
            }
            for device in updated {
                _ = conn.send(.deviceUpdated(device: device))
            }
            for id in disconnectedIDs {
                _ = conn.send(.deviceDisconnected(deviceID: id.uuidString))
            }
        }

        if !removedMounts.isEmpty {
            notifyStateChanged()
        }
    }

    // MARK: - Actions & Queries

    func invokeAction(
        pluginID: String,
        actionID: String,
        deviceID: UUID? = nil,
        timeout: TimeInterval = 10.0
    ) async -> (ok: Bool, error: String?) {
        lock.lock()
        let connection = connectionsByPluginID[pluginID]
        lock.unlock()

        guard let connection else {
            return (false, "plugin '\(pluginID)' is not running or connected")
        }

        let requestID = UUID().uuidString
        let message = PluginIPCMessage.invokeAction(
            requestID: requestID,
            actionID: actionID,
            deviceID: deviceID?.uuidString
        )

        return await withCheckedContinuation { continuation in
            lock.lock()
            pendingActions[requestID] = continuation
            lock.unlock()

            guard connection.send(message) else {
                lock.lock()
                let removed = pendingActions.removeValue(forKey: requestID)
                lock.unlock()
                removed?.resume(returning: (false, "failed to send action to plugin '\(pluginID)'"))
                return
            }

            let timeoutNanos = UInt64(max(0.1, timeout) * 1_000_000_000)
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNanos)
                guard let self else { return }
                self.lock.lock()
                let expired = self.pendingActions.removeValue(forKey: requestID)
                self.lock.unlock()
                expired?.resume(returning: (false, "timed out waiting for plugin '\(pluginID)' action '\(actionID)'"))
            }
        }
    }

    func isPluginRunning(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let proc = processes[id], proc.isRunning {
            return true
        }
        return connectionsByPluginID[id] != nil
    }

    func mountState(for deviceID: UUID) -> PluginMountState? {
        lock.lock()
        defer { lock.unlock() }
        return mountStatesByDeviceID[deviceID]
    }

    func allMountStates() -> [PluginMountState] {
        lock.lock()
        defer { lock.unlock() }
        return Array(mountStatesByDeviceID.values).sorted { $0.deviceName < $1.deviceName }
    }

    func pluginSummaries(disabledPlugins: Set<String>) -> [PluginStatusSummary] {
        let installedList = installer.listInstalled()
        let installedByID = Dictionary(uniqueKeysWithValues: installedList.map { ($0.manifest.id, $0) })

        lock.lock()
        let registryByID = registryCache
        let runningProcesses = processes
        let connectedPlugins = connectionsByPluginID
        lock.unlock()

        let allIDs = Set(installedByID.keys).union(registryByID.keys).sorted()
        return allIDs.map { id in
            let installed = installedByID[id]
            let remote = registryByID[id]
            let isRunning = (runningProcesses[id]?.isRunning == true) || (connectedPlugins[id] != nil)
            return PluginStatusSummary(
                id: id,
                name: installed?.manifest.name ?? remote?.name ?? id,
                installedVersion: installed?.manifest.version,
                availableVersion: remote?.version,
                enabled: installed != nil && !disabledPlugins.contains(id),
                running: isRunning,
                channel: installed?.record.channel,
                capabilities: installed?.manifest.capabilities ?? remote?.capabilities ?? [],
                menuActions: installed?.manifest.menuActions ?? []
            )
        }
    }

    // MARK: - Unix Domain Socket Server (`plugins.sock`, 0600)

    private func startSocketServer() throws {
        let parentDir = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let path = socketURL.path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8Path = Array(path.utf8)
        guard utf8Path.count < maxPathLen else {
            throw PluginManagerError.socketPathTooLong(path)
        }

        _ = unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PluginManagerError.socketCreationFailed(errno)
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
            Darwin.close(fd)
            throw PluginManagerError.bindFailed(err)
        }

        _ = chmod(path, S_IRUSR | S_IWUSR)

        guard listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = unlink(path)
            throw PluginManagerError.listenFailed(err)
        }

        lock.lock()
        serverFD = fd
        running = true
        lock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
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

            let connection = PluginConnection(fd: clientFD)
            lock.lock()
            connectionsByID[connection.id] = connection
            lock.unlock()

            ioQueue.async { [weak self] in
                self?.readLoop(for: connection)
            }
        }
    }

    private func readLoop(for connection: PluginConnection) {
        defer {
            handleConnectionClosed(connection)
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        while true {
            let n = recv(connection.fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 {
                break
            }
            buffer.append(contentsOf: chunk[0..<n])

            while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[..<newlineIdx])
                buffer.removeSubrange(...newlineIdx)
                guard !lineData.isEmpty else { continue }
                if let message = try? decoder.decode(PluginIPCMessage.self, from: lineData) {
                    handleIncomingMessage(message, from: connection)
                }
            }

            if buffer.count > 1_048_576 {
                break
            }
        }
    }

    private func handleIncomingMessage(_ message: PluginIPCMessage, from connection: PluginConnection) {
        switch message {
        case .register(let pluginID, let version):
            guard PluginInstaller.isValidPluginID(pluginID) else { return }
            lock.lock()
            connection.pluginID = pluginID
            connection.version = version
            connectionsByPluginID[pluginID] = connection
            let snapshot = Array(connectedClients.values).sorted { $0.connectedAt < $1.connectedAt }
            lock.unlock()

            for device in snapshot {
                _ = connection.send(.deviceConnected(device: device))
            }
            notifyStateChanged()

        case .statusUpdate(let pluginID, let deviceIDString, let deviceName, let mounted, let mountPath):
            guard let deviceID = UUID(uuidString: deviceIDString) else { return }

            var previousPath: String?
            lock.lock()
            previousPath = mountStatesByDeviceID[deviceID]?.mountPath
            let resolvedName = deviceName ?? connectedClients[deviceID]?.name ?? deviceIDString
            if mounted {
                mountStatesByDeviceID[deviceID] = PluginMountState(
                    pluginID: pluginID,
                    deviceID: deviceID,
                    deviceName: resolvedName,
                    mounted: true,
                    mountPath: mountPath
                )
            } else {
                mountStatesByDeviceID.removeValue(forKey: deviceID)
            }
            lock.unlock()

            if mounted, let path = mountPath, !path.isEmpty {
                sidebarBridge.addSidebarFavorite(
                    for: URL(fileURLWithPath: path, isDirectory: true),
                    displayName: resolvedName
                )
            } else if !mounted {
                let pathToRemove = (mountPath?.isEmpty == false ? mountPath : previousPath)
                if let pathToRemove, !pathToRemove.isEmpty {
                    sidebarBridge.removeSidebarFavorite(for: URL(fileURLWithPath: pathToRemove, isDirectory: true))
                }
            }
            notifyStateChanged()

        case .actionResult(let requestID, let ok, let error):
            lock.lock()
            let continuation = pendingActions.removeValue(forKey: requestID)
            lock.unlock()
            continuation?.resume(returning: (ok, error))

        default:
            break
        }
    }

    private func handleConnectionClosed(_ connection: PluginConnection) {
        connection.close()

        var removedMounts: [PluginMountState] = []
        lock.lock()
        connectionsByID.removeValue(forKey: connection.id)
        if let pluginID = connection.pluginID, connectionsByPluginID[pluginID]?.id == connection.id {
            connectionsByPluginID.removeValue(forKey: pluginID)
            let mounts = mountStatesByDeviceID.values.filter { $0.pluginID == pluginID }
            for mount in mounts {
                mountStatesByDeviceID.removeValue(forKey: mount.deviceID)
                removedMounts.append(mount)
            }
        }
        lock.unlock()

        for mount in removedMounts {
            if let path = mount.mountPath, !path.isEmpty {
                sidebarBridge.removeSidebarFavorite(for: URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        notifyStateChanged()
    }

    private func notifyStateChanged() {
        onStateChanged?()
    }
}
