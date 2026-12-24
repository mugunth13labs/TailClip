import AppKit
import Foundation

final class DaemonApp: NSObject, NSApplicationDelegate, ServerEventHandler, @unchecked Sendable {
    private var config: TailClipConfig
    private var token: String
    private let staging = TransferStaging()

    private var server: HTTPWebSocketServer?
    private var currentBindAddress: String?
    private var controlServer: ControlIPCServer?
    private var networkMonitor: TailscaleNetworkMonitor?
    private var clipboardMonitor: ClipboardMonitor?
    private var menuBarController: MenuBarController?
    private var popoverController: UnifiedPopoverController?
    private var pluginManager: PluginManager?
    private let appUpdater = AppUpdater()
    private var latestUpdateCandidate: AppUpdateCandidate?

    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?
    private var memoryTimer: DispatchSourceTimer?
    private var currentMemoryBytes: UInt64 = ProcessMetrics.memoryFootprintBytes()
    private var isShuttingDown = false

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        do {
            let daemon = try DaemonApp(launch: ())
            app.delegate = daemon
            app.run()
        } catch {
            fputs("tailclip daemon failed to start: \(error)\n", stderr)
            exit(1)
        }
    }

    private init(launch: Void) throws {
        let loaded = try TailClipConfig.load()
        try loaded.ensureDirectories()
        let loadedToken = try loaded.loadOrCreateToken()
        self.config = loaded
        self.token = loadedToken
        super.init()
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupSignalHandlers()

        currentMemoryBytes = ProcessMetrics.memoryFootprintBytes()
        let menuBar = MenuBarController(
            bindAddress: nil,
            port: config.port,
            isPaused: config.paused,
            clients: [],
            memoryBytes: currentMemoryBytes,
            downloadsURL: config.downloadsDirectory
        )
        let popover = UnifiedPopoverController(
            lastTargetDeviceName: config.lastTargetDeviceName,
            anchorButtonProvider: { [weak menuBar] in
                menuBar?.statusButton
            },
            pairingURIProvider: { [weak self] in
                self?.currentPairingURI() ?? ""
            }
        )
        popover.onRotateToken = { [weak self] in
            self?.rotateTokenAndUpdate() ?? ""
        }
        popover.onRememberTargetName = { [weak self] name in
            self?.rememberTargetDeviceName(name)
        }
        popover.onCancelTransfer = { [weak self] id in
            self?.server?.cancelTransfer(id: id)
        }
        popover.onConfirmSend = { [weak self] item, selection in
            self?.handleConfirmSend(item: item, selection: selection)
        }
        popover.onRetryFailedTransfer = { [weak self] outcome in
            self?.handleRetryFailedTransfer(outcome)
        }
        self.popoverController = popover

        menuBar.onTogglePause = { [weak self] in
            self?.setPaused(!(self?.config.paused ?? false))
        }
        menuBar.onShowPairingQR = { [weak popover] in
            popover?.showPairingQR()
        }
        menuBar.onMenuWillOpen = { [weak popover] in
            popover?.handleMenuWillOpen()
        }
        menuBar.onMenuDidClose = { [weak popover] in
            popover?.handleMenuDidClose()
        }
        menuBar.onOpenDownloads = { [weak self] in
            guard let self else { return }
            try? self.config.ensureDirectories()
            NSWorkspace.shared.open(self.config.downloadsDirectory)
        }
        menuBar.onBrowseDevice = { [weak self] deviceID in
            self?.invokeFileExplorerAction("browse_device", deviceID: deviceID)
        }
        menuBar.onUnmountDevice = { [weak self] deviceID in
            self?.invokeFileExplorerAction("unmount_device", deviceID: deviceID)
        }
        menuBar.onUnmountAllDevices = { [weak self] in
            self?.invokeFileExplorerAction("unmount_all", deviceID: nil)
        }
        menuBar.onBrowsePhotos = { [weak self] deviceID in
            self?.invokePhotoExplorerAction("open_photos", deviceID: deviceID)
        }
        menuBar.onOpenPhotoExplorer = { [weak self] in
            self?.invokePhotoExplorerAction("open_window", deviceID: nil)
        }
        menuBar.onClearPhotoCache = { [weak self] in
            self?.clearPhotoCacheAndPlugin()
        }
        menuBar.onInstallPlugin = { [weak self] pluginID in
            guard let self else { return }
            Task { [weak self] in
                _ = await self?.installOrUpdatePlugin(id: pluginID, channel: nil)
            }
        }
        menuBar.onUpdatePlugin = { [weak self] pluginID in
            guard let self else { return }
            Task { [weak self] in
                _ = await self?.installOrUpdatePlugin(id: pluginID, channel: nil)
            }
        }
        menuBar.onEnablePlugin = { [weak self] pluginID in
            self?.setPluginEnabled(pluginID, enabled: true)
        }
        menuBar.onDisablePlugin = { [weak self] pluginID in
            self?.setPluginEnabled(pluginID, enabled: false)
        }
        menuBar.onUninstallPlugin = { [weak self] pluginID in
            _ = self?.uninstallPlugin(id: pluginID)
        }
        menuBar.onCheckPluginUpdates = { [weak self] in
            self?.checkForPluginUpdates()
        }
        menuBar.onCheckAppUpdates = { [weak self] in
            self?.checkForAppUpdates()
        }
        menuBar.onInstallAppUpdate = { [weak self] in
            if let candidate = self?.latestUpdateCandidate {
                self?.installAppUpdate(candidate: candidate)
            } else {
                self?.checkForAppUpdates()
            }
        }
        menuBar.onSetPluginChannel = { [weak self] channel in
            self?.setPluginChannel(channel)
        }
        menuBar.onQuit = { [weak self] in
            self?.shutdownAndTerminate()
        }
        self.menuBarController = menuBar

        startPluginManager()

        let useMockPasteboard = ProcessInfo.processInfo.environment["TAILCLIP_MOCK_PASTEBOARD"] == "1"
        let pasteboard: PasteboardProvider = useMockPasteboard ? MockPasteboardProvider() : SystemPasteboardProvider()
        let monitor = ClipboardMonitor(pasteboard: pasteboard, pollInterval: 0.25) { [weak self] payload in
            DispatchQueue.main.async {
                self?.handleLocalClipboardPayload(payload)
            }
        }
        monitor.isPaused = config.paused
        monitor.start()
        self.clipboardMonitor = monitor

        startMemorySampler()
        startControlIPC()
        startNetworking()
        refreshMenuBar()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupResources()
    }

    // MARK: - Networking & Lifecycle

    private func startControlIPC() {
        let ipc = ControlIPCServer(socketURL: config.controlSocketURL) { [weak self] request in
            await self?.handleControlRequest(request) ?? ControlResponse(ok: false, error: "daemon_unavailable")
        }
        do {
            try ipc.start()
            self.controlServer = ipc
        } catch {
            fputs("Warning: failed to start control.sock at \(config.controlSocketURL.path): \(error)\n", stderr)
        }
    }

    private func startNetworking() {
        if let override = config.bindAddressOverride, !override.isEmpty {
            bindServer(to: override)
            return
        }

        if let initial = TailscaleNetworkMonitor.detectTailscaleIPv4() {
            bindServer(to: initial.ipAddress)
        } else {
            refreshMenuBar()
        }

        let monitor = TailscaleNetworkMonitor { [weak self] iface in
            DispatchQueue.main.async {
                self?.handleNetworkChange(iface)
            }
        }
        monitor.start()
        self.networkMonitor = monitor
    }

    private func handleNetworkChange(_ iface: TailscaleInterface?) {
        guard config.bindAddressOverride == nil else { return }
        if let iface {
            if currentBindAddress != iface.ipAddress || server == nil {
                bindServer(to: iface.ipAddress)
            }
        } else {
            stopHTTPServer()
            currentBindAddress = nil
            refreshMenuBar()
        }
    }

    private func bindServer(to bindAddress: String) {
        stopHTTPServer()

        let httpServer = HTTPWebSocketServer(
            config: config,
            bindAddress: bindAddress,
            port: config.port,
            token: token,
            staging: staging,
            eventHandler: self
        )
        httpServer.isPaused = config.paused
        self.server = httpServer
        self.currentBindAddress = bindAddress

        let configuredPort = config.port
        Task { [weak self] in
            do {
                try await httpServer.start()
                DispatchQueue.main.async { [weak self] in
                    self?.refreshMenuBar()
                }
            } catch {
                fputs("HTTPWebSocketServer failed on \(bindAddress):\(configuredPort): \(error)\n", stderr)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.server === httpServer {
                        self.server = nil
                        self.currentBindAddress = nil
                        self.refreshMenuBar()
                    }
                }
            }
        }
    }

    private func stopHTTPServer() {
        server?.stop()
        server = nil
    }

    private func effectivePort() -> UInt16 {
        if let active = server?.actualPort, active != 0 {
            return active
        }
        return config.port
    }

    private func currentPairingURI() -> String {
        let host: String
        if let bind = currentBindAddress, !bind.isEmpty {
            host = TailscaleNetworkMonitor.resolvePairingHost(bindAddress: bind, fallbackHost: config.hostName)
        } else {
            host = config.hostName
        }
        return config.pairingURI(host: host, port: effectivePort(), token: token)
    }

    private func refreshMenuBar() {
        let clients = server?.connectedClients() ?? []
        menuBarController?.updateState(
            bindAddress: currentBindAddress,
            port: effectivePort(),
            isPaused: config.paused,
            clients: clients
        )
        let disabled = Set(config.disabledPlugins)
        let summaries = pluginManager?.pluginSummaries(disabledPlugins: disabled) ?? []
        let mounts = pluginManager?.allMountStates() ?? []
        menuBarController?.updatePlugins(summaries, mounts: mounts, channel: config.pluginChannel)
    }

    // MARK: - Plugins

    private func startPluginManager() {
        let manager = PluginManager(config: config)
        manager.onStateChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshMenuBar()
            }
        }
        do {
            try manager.start(disabledPlugins: Set(config.disabledPlugins))
            self.pluginManager = manager
            let channel = config.pluginChannel
            Task.detached {
                _ = try? await manager.refreshRegistry(channel: channel)
            }
        } catch {
            fputs("Warning: failed to start PluginManager at \(config.pluginSocketURL.path): \(error)\n", stderr)
        }
    }

    private func checkForPluginUpdates() {
        guard let manager = pluginManager else { return }
        let channel = config.pluginChannel
        Task.detached { [weak self] in
            do {
                _ = try await manager.refreshRegistry(channel: channel)
            } catch {
                fputs("Failed to check for plugin updates: \(error)\n", stderr)
            }
            DispatchQueue.main.async {
                self?.refreshMenuBar()
            }
        }
    }

    private func checkForAppUpdates() {
        menuBarController?.updateAppUpdateState(.checking)
        Task { [weak self] in
            guard let self else { return }
            do {
                let candidate = try await appUpdater.checkForUpdate(channel: config.pluginChannel)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if let candidate {
                        self.latestUpdateCandidate = candidate
                        self.menuBarController?.updateAppUpdateState(.available(candidate))
                        let alert = NSAlert()
                        alert.messageText = "Update Available: v\(candidate.manifest.version) (\(candidate.manifest.buildNumber))"
                        alert.informativeText = "A new version of TailClip is available. Would you like to download and install it now?"
                        alert.addButton(withTitle: "Install Update")
                        alert.addButton(withTitle: "Later")
                        if alert.runModal() == .alertFirstButtonReturn {
                            self.installAppUpdate(candidate: candidate)
                        }
                    } else {
                        self.latestUpdateCandidate = nil
                        self.menuBarController?.updateAppUpdateState(.upToDate)
                        let alert = NSAlert()
                        alert.messageText = "You're Up to Date"
                        alert.informativeText = "TailClip \(AppUpdater.formattedAppVersion()) is currently the latest version on the \(config.pluginChannel.rawValue) channel."
                        alert.addButton(withTitle: "OK")
                        alert.runModal()
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.menuBarController?.updateAppUpdateState(.failed(error.localizedDescription))
                    let alert = NSAlert()
                    alert.messageText = "Update Check Failed"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }

    private func installAppUpdate(candidate: AppUpdateCandidate) {
        menuBarController?.updateAppUpdateState(.downloading)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await appUpdater.downloadAndInstall(candidate: candidate) { [weak self] in
                    guard let self else { return }
                    if let manager = self.pluginManager {
                        let semaphore = DispatchSemaphore(value: 0)
                        Task.detached {
                            _ = await manager.invokeAction(pluginID: "file-explorer", actionID: "unmount_all", deviceID: nil)
                            semaphore.signal()
                        }
                        _ = semaphore.wait(timeout: .now() + 2.0)
                        manager.stop()
                    }
                    self.stopHTTPServer()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.menuBarController?.updateAppUpdateState(.failed(error.localizedDescription))
                    let alert = NSAlert()
                    alert.messageText = "Update Installation Failed"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }

    private func setPluginChannel(_ channel: PluginChannel) {
        config.pluginChannel = channel
        try? config.save()
        refreshMenuBar()
        checkForPluginUpdates()
    }

    private func setPluginEnabled(_ id: String, enabled: Bool) {
        guard PluginInstaller.isValidPluginID(id) else { return }
        var disabled = Set(config.disabledPlugins)
        if enabled {
            disabled.remove(id)
        } else {
            disabled.insert(id)
        }
        config.disabledPlugins = disabled.sorted()
        try? config.save()
        pluginManager?.syncPlugins(disabledPlugins: disabled)
        refreshMenuBar()
    }

    private func installOrUpdatePlugin(id: String, channel: PluginChannel?) async -> (ok: Bool, message: String?, error: String?) {
        guard let manager = pluginManager else {
            return (false, nil, "plugin_manager_unavailable")
        }
        let targetChannel = await MainActor.run { channel ?? config.pluginChannel }
        let disabled = await MainActor.run { Set(config.disabledPlugins) }
        do {
            let record = try await manager.installPlugin(id: id, channel: targetChannel, disabledPlugins: disabled)
            await MainActor.run {
                self.refreshMenuBar()
            }
            return (true, "Installed \(record.id) v\(record.version) (\(record.channel.rawValue))", nil)
        } catch {
            return (false, nil, error.localizedDescription)
        }
    }

    private func uninstallPlugin(id: String) -> (ok: Bool, error: String?) {
        guard let manager = pluginManager else {
            return (false, "plugin_manager_unavailable")
        }
        do {
            try manager.uninstallPlugin(id: id)
            if id == "photo-explorer" {
                let cacheDir = config.homeDirectory.appendingPathComponent("cache/photo-explorer", isDirectory: true)
                try? FileManager.default.removeItem(at: cacheDir)
            }
            var disabled = Set(config.disabledPlugins)
            disabled.remove(id)
            config.disabledPlugins = disabled.sorted()
            try? config.save()
            refreshMenuBar()
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func invokePhotoExplorerAction(_ actionID: String, deviceID: UUID?) {
        guard let manager = pluginManager else { return }
        Task.detached { [weak self] in
            let result = await manager.invokeAction(
                pluginID: "photo-explorer",
                actionID: actionID,
                deviceID: deviceID
            )
            if !result.ok, let err = result.error {
                fputs("Plugin action '\(actionID)' failed: \(err)\n", stderr)
            }
            DispatchQueue.main.async {
                self?.refreshMenuBar()
            }
        }
    }

    private func clearPhotoCacheAndPlugin() {
        let cacheDir = config.homeDirectory.appendingPathComponent("cache/photo-explorer", isDirectory: true)
        try? FileManager.default.removeItem(at: cacheDir)

        let summaries = pluginManager?.pluginSummaries(disabledPlugins: Set(config.disabledPlugins)) ?? []
        if let photoPlugin = summaries.first(where: { $0.id == "photo-explorer" }), photoPlugin.running {
            invokePhotoExplorerAction("clear_cache", deviceID: nil)
        }
    }

    private func invokeFileExplorerAction(_ actionID: String, deviceID: UUID?) {
        guard let manager = pluginManager else { return }
        Task.detached { [weak self] in
            let result = await manager.invokeAction(
                pluginID: "file-explorer",
                actionID: actionID,
                deviceID: deviceID
            )
            if !result.ok, let err = result.error {
                fputs("Plugin action '\(actionID)' failed: \(err)\n", stderr)
            }
            DispatchQueue.main.async {
                self?.refreshMenuBar()
            }
        }
    }

    private func resolveBrowseDevice(named query: String?) -> ConnectedClientInfo? {
        let clients = server?.connectedClients() ?? []
        if let rawQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuery.isEmpty {
            if let uuid = UUID(uuidString: rawQuery),
               let exactID = clients.first(where: { $0.id == uuid }) {
                return exactID
            }
            if let exactName = clients.first(where: { $0.name.caseInsensitiveCompare(rawQuery) == .orderedSame }) {
                return exactName
            }
            return clients.first(where: { $0.name.localizedCaseInsensitiveContains(rawQuery) })
        }
        return clients.first(where: { $0.supportsFileExplorer }) ?? clients.first
    }

    private func resolveBrowsePhotosDevice(named query: String?) -> ConnectedClientInfo? {
        let clients = server?.connectedClients() ?? []
        if let rawQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuery.isEmpty {
            if let uuid = UUID(uuidString: rawQuery),
               let exactID = clients.first(where: { $0.id == uuid }) {
                return exactID
            }
            if let exactName = clients.first(where: { $0.name.caseInsensitiveCompare(rawQuery) == .orderedSame }) {
                return exactName
            }
            return clients.first(where: { $0.name.localizedCaseInsensitiveContains(rawQuery) })
        }
        return clients.first(where: { $0.supportsPhotoExplorer }) ?? clients.first
    }

    // MARK: - Pause, Config, Token

    private func setPaused(_ paused: Bool) {
        config.paused = paused
        try? config.save()
        clipboardMonitor?.isPaused = paused
        server?.isPaused = paused
        if paused {
            invokeFileExplorerAction("unmount_all", deviceID: nil)
        }
        refreshMenuBar()
    }

    private func rememberTargetDeviceName(_ name: String) {
        config.lastTargetDeviceName = name
        try? config.save()
    }

    private func rotateTokenAndUpdate() -> String {
        do {
            let newToken = try config.rotateToken()
            self.token = newToken
            server?.updateToken(newToken)
        } catch {
            fputs("Failed to rotate token: \(error)\n", stderr)
        }
        return currentPairingURI()
    }

    // MARK: - Outbound Clipboard & HUD Confirm

    enum ClipboardOutboundRoute: Equatable {
        case autoSendText(text: String, sha256: String)
        case confirm(HUDConfirmItem)
    }

    static func outboundRoute(for payload: ClipboardPayload) -> ClipboardOutboundRoute {
        switch payload {
        case .text(let text, let sha256):
            if !ClipboardMonitor.requiresConfirmationForText(text) {
                return .autoSendText(text: text, sha256: sha256)
            }
            let sentenceCount = ClipboardMonitor.sentenceCount(of: text, limit: 1000)
            return .confirm(
                HUDConfirmItem(
                    content: .text(
                        text: text,
                        sha256: sha256,
                        byteCount: UInt64(text.utf8.count),
                        sentenceCount: sentenceCount
                    )
                )
            )

        case .image(let data, let mime, let filename, _):
            return .confirm(
                HUDConfirmItem(
                    content: .image(data: data, filename: filename, mime: mime)
                )
            )

        case .file(let urls, let stagedData, let filename, let mime, let size, _):
            return .confirm(
                HUDConfirmItem(
                    content: .file(urls: urls, stagedData: stagedData, filename: filename, mime: mime, size: size)
                )
            )
        }
    }

    static func resolveRetryTargetSessionIDs(
        outcome: TransferOutcome,
        connectedClients: [ConnectedClientInfo]
    ) -> Set<UUID> {
        let connectedIDs = Set(connectedClients.map(\.id))
        let directMatches = outcome.targetSessionIDs.intersection(connectedIDs)
        if !directMatches.isEmpty {
            return directMatches
        }
        if outcome.deviceName.hasPrefix("All (") {
            return connectedIDs
        }
        return Set(connectedClients.filter { $0.name == outcome.deviceName }.map(\.id))
    }

    private static func buildQueuedOutboundFiles(from urls: [URL]) -> [HTTPWebSocketServer.QueuedOutboundFile] {
        urls.compactMap { url in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return nil
            }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let fileSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            let fileMime = ClipboardMonitor.mimeType(for: url)
            return HTTPWebSocketServer.QueuedOutboundFile(
                url: url,
                filename: url.lastPathComponent,
                mime: fileMime,
                size: fileSize
            )
        }
    }

    private func handleLocalClipboardPayload(_ payload: ClipboardPayload) {
        guard !config.paused, let server else { return }
        let clients = server.connectedClients()

        switch Self.outboundRoute(for: payload) {
        case .autoSendText(let text, let sha256):
            server.sendText(text, sha256: sha256)

        case .confirm(let item):
            guard !clients.isEmpty else { return }
            popoverController?.showConfirm(item: item, clients: clients)
        }
    }

    private func handleConfirmSend(item: HUDConfirmItem, selection: HUDTargetSelection) {
        guard let server else {
            popoverController?.hide()
            return
        }
        let targetIDs = selection.sessionIDs
        guard !targetIDs.isEmpty else {
            popoverController?.hide()
            return
        }

        var didStage = false
        switch item.content {
        case .text(let text, let sha256, _, _):
            let sentCount = server.sendText(text, sha256: sha256, targetSessionIDs: targetIDs)
            let targetLabel: String
            switch selection {
            case .all(let clients):
                targetLabel = "All (\(clients.count))"
            case .single(let client):
                targetLabel = client.name
            }
            if sentCount > 0 {
                popoverController?.showOutcome(
                    TransferOutcome(
                        transferID: UUID(),
                        direction: .upload,
                        filename: "text",
                        deviceName: targetLabel,
                        success: true,
                        message: targetLabel
                    )
                )
            } else {
                popoverController?.showOutcome(
                    TransferOutcome(
                        transferID: UUID(),
                        direction: .upload,
                        filename: "text",
                        deviceName: targetLabel,
                        success: false,
                        message: "Device disconnected"
                    )
                )
            }
            didStage = true

        case .image(let data, let filename, let mime):
            if server.stageAndOffer(
                kind: .image,
                payload: .data(data: data, filename: filename, mime: mime),
                targetSessionIDs: targetIDs
            ) != nil {
                didStage = true
            }

        case .file(let urls, let stagedData, let filename, let mime, _):
            if let stagedData {
                if server.stageAndOffer(
                    kind: .file,
                    payload: .data(data: stagedData, filename: filename, mime: mime),
                    targetSessionIDs: targetIDs
                ) != nil {
                    didStage = true
                }
            } else {
                let queuedFiles = Self.buildQueuedOutboundFiles(from: urls)
                if server.stageAndOfferFiles(queuedFiles, targetSessionIDs: targetIDs, maxConcurrent: 3) != nil {
                    didStage = true
                }
            }
        }

        if !didStage {
            popoverController?.hide()
        }
    }

    private func handleRetryFailedTransfer(_ outcome: TransferOutcome) {
        let validURLs = outcome.failedItems.compactMap(\.url).filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
        guard !validURLs.isEmpty else {
            popoverController?.showOutcome(
                TransferOutcome(
                    transferID: UUID(),
                    direction: .upload,
                    filename: outcome.filename,
                    deviceName: outcome.deviceName,
                    success: false,
                    message: "Files no longer available"
                )
            )
            return
        }

        guard let server else {
            popoverController?.showOutcome(
                TransferOutcome(
                    transferID: UUID(),
                    direction: .upload,
                    filename: outcome.filename,
                    deviceName: outcome.deviceName,
                    success: false,
                    message: "Device disconnected"
                )
            )
            return
        }

        let targetIDs = Self.resolveRetryTargetSessionIDs(
            outcome: outcome,
            connectedClients: server.connectedClients()
        )
        guard !targetIDs.isEmpty else {
            popoverController?.showOutcome(
                TransferOutcome(
                    transferID: UUID(),
                    direction: .upload,
                    filename: outcome.filename,
                    deviceName: outcome.deviceName,
                    success: false,
                    message: "Device disconnected"
                )
            )
            return
        }

        let queuedFiles = Self.buildQueuedOutboundFiles(from: validURLs)
        guard !queuedFiles.isEmpty else {
            popoverController?.showOutcome(
                TransferOutcome(
                    transferID: UUID(),
                    direction: .upload,
                    filename: outcome.filename,
                    deviceName: outcome.deviceName,
                    success: false,
                    message: "Files no longer available"
                )
            )
            return
        }

        if server.stageAndOfferFiles(queuedFiles, targetSessionIDs: targetIDs, maxConcurrent: 3) == nil {
            popoverController?.showOutcome(
                TransferOutcome(
                    transferID: UUID(),
                    direction: .upload,
                    filename: outcome.filename,
                    deviceName: outcome.deviceName,
                    success: false,
                    message: "Device disconnected"
                )
            )
        }
    }

    // MARK: - ServerEventHandler

    func serverDidUpdateClients(_ clients: [ConnectedClientInfo]) {
        pluginManager?.updateConnectedClients(clients)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshMenuBar()
            self.popoverController?.updateConnectedClients(clients)
        }
    }

    func serverDidReceiveClip(_ clip: InboundClip) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let monitor = self.clipboardMonitor else { return }
            switch clip {
            case .text(let text, let sha256, _):
                monitor.applyIncomingText(text, sha256: sha256)

            case .image(let savedURL, let data, let mime, _, _):
                if NSImage(data: data) != nil {
                    monitor.applyIncomingImage(data, mime: mime)
                } else {
                    monitor.applyIncomingFileURL(savedURL)
                }

            case .file(let savedURL, _, _, _, _):
                monitor.applyIncomingFileURL(savedURL)
            }
        }
    }

    func serverDidUpdateTransferProgress(_ progress: TransferProgress) {
        DispatchQueue.main.async { [weak self] in
            self?.popoverController?.showProgress(progress)
        }
    }

    func serverDidFinishTransfer(_ outcome: TransferOutcome) {
        DispatchQueue.main.async { [weak self] in
            self?.popoverController?.showOutcome(outcome)
        }
    }

    // MARK: - ControlIPC

    private func handleControlRequest(_ request: ControlRequest) async -> ControlResponse {
        switch request.command {
        case "plugin_install", "plugin_update":
            guard let pluginID = request.pluginID, !pluginID.isEmpty else {
                return await MainActor.run {
                    buildControlResponse(ok: false, error: "missing_plugin_id")
                }
            }
            let outcome = await installOrUpdatePlugin(id: pluginID, channel: request.channel)
            return await MainActor.run {
                buildControlResponse(ok: outcome.ok, message: outcome.message, error: outcome.error)
            }

        case "browse":
            let device = await MainActor.run { resolveBrowseDevice(named: request.device) }
            guard let device else {
                return await MainActor.run {
                    buildControlResponse(ok: false, error: "no_matching_device_connected")
                }
            }
            guard let manager = pluginManager else {
                return await MainActor.run {
                    buildControlResponse(ok: false, error: "plugin_manager_unavailable")
                }
            }
            let result = await manager.invokeAction(
                pluginID: "file-explorer",
                actionID: "browse_device",
                deviceID: device.id,
                timeout: 12.0
            )
            return await MainActor.run {
                self.refreshMenuBar()
                return buildControlResponse(
                    ok: result.ok,
                    message: result.ok ? "Browsing \(device.name) in Finder" : nil,
                    error: result.error
                )
            }

        case "photos", "plugin_photos":
            let device = await MainActor.run { resolveBrowsePhotosDevice(named: request.device) }
            guard let manager = pluginManager else {
                return await MainActor.run {
                    buildControlResponse(ok: false, error: "plugin_manager_unavailable")
                }
            }
            let actionID = device != nil ? "open_photos" : "open_window"
            let deviceID = device?.id
            let result = await manager.invokeAction(
                pluginID: "photo-explorer",
                actionID: actionID,
                deviceID: deviceID,
                timeout: 12.0
            )
            return await MainActor.run {
                self.refreshMenuBar()
                return buildControlResponse(
                    ok: result.ok,
                    message: result.ok ? (device != nil ? "Browsing photos for \(device!.name)" : "Opened Photo Explorer") : nil,
                    error: result.error
                )
            }

        default:
            break
        }

        return await MainActor.run {
            switch request.command {
            case "status", "plugin_list":
                return buildControlResponse(ok: true)

            case "pair":
                if request.rotate == true {
                    _ = rotateTokenAndUpdate()
                }
                return buildControlResponse(ok: true)

            case "pause":
                setPaused(true)
                return buildControlResponse(ok: true)

            case "resume":
                setPaused(false)
                return buildControlResponse(ok: true)

            case "toggle":
                setPaused(!config.paused)
                return buildControlResponse(ok: true)

            case "plugin_enable":
                guard let pluginID = request.pluginID, PluginInstaller.isValidPluginID(pluginID) else {
                    return buildControlResponse(ok: false, error: "invalid_plugin_id")
                }
                setPluginEnabled(pluginID, enabled: true)
                return buildControlResponse(ok: true, message: "Enabled plugin '\(pluginID)'")

            case "plugin_disable":
                guard let pluginID = request.pluginID, PluginInstaller.isValidPluginID(pluginID) else {
                    return buildControlResponse(ok: false, error: "invalid_plugin_id")
                }
                setPluginEnabled(pluginID, enabled: false)
                return buildControlResponse(ok: true, message: "Disabled plugin '\(pluginID)'")

            case "plugin_remove":
                guard let pluginID = request.pluginID, PluginInstaller.isValidPluginID(pluginID) else {
                    return buildControlResponse(ok: false, error: "invalid_plugin_id")
                }
                let result = uninstallPlugin(id: pluginID)
                return buildControlResponse(
                    ok: result.ok,
                    message: result.ok ? "Removed plugin '\(pluginID)'" : nil,
                    error: result.error
                )

            case "down":
                let resp = buildControlResponse(ok: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.shutdownAndTerminate()
                }
                return resp

            default:
                return buildControlResponse(ok: false, error: "unknown_command")
            }
        }
    }

    private func buildControlResponse(ok: Bool, message: String? = nil, error: String? = nil) -> ControlResponse {
        currentMemoryBytes = ProcessMetrics.memoryFootprintBytes()
        let disabled = Set(config.disabledPlugins)
        return ControlResponse(
            ok: ok,
            paused: config.paused,
            host: config.hostName,
            bind: currentBindAddress,
            port: effectivePort(),
            pairingURI: currentPairingURI(),
            clients: server?.connectedClients() ?? [],
            memoryBytes: currentMemoryBytes,
            plugins: pluginManager?.pluginSummaries(disabledPlugins: disabled),
            mounts: pluginManager?.allMountStates(),
            message: message,
            error: error
        )
    }

    // MARK: - Memory Sampler (13s)

    private func startMemorySampler() {
        memoryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 13.0, repeating: 13.0, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let footprint = ProcessMetrics.memoryFootprintBytes()
            self.currentMemoryBytes = footprint
            self.menuBarController?.updateMemoryUsage(bytes: footprint)
        }
        timer.resume()
        memoryTimer = timer
    }

    // MARK: - Signals & Shutdown

    private func setupSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.shutdownAndTerminate()
        }
        intSource.resume()
        self.sigIntSource = intSource

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.shutdownAndTerminate()
        }
        termSource.resume()
        self.sigTermSource = termSource
    }

    private func cleanupResources() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        sigIntSource?.cancel()
        sigTermSource?.cancel()
        memoryTimer?.cancel()
        memoryTimer = nil
        clipboardMonitor?.stop()
        networkMonitor?.stop()
        popoverController?.hide()
        pluginManager?.stop()
        stopHTTPServer()
        controlServer?.stop()
    }

    private func shutdownAndTerminate() {
        cleanupResources()
        NSApp.terminate(nil)
    }
}
