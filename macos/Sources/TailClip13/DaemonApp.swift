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
            fputs("tailclip13 daemon failed to start: \(error)\n", stderr)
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
        menuBar.onQuit = { [weak self] in
            self?.shutdownAndTerminate()
        }
        self.menuBarController = menuBar

        let useMockPasteboard = ProcessInfo.processInfo.environment["TAILCLIP13_MOCK_PASTEBOARD"] == "1"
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
    }

    // MARK: - Pause, Config, Token

    private func setPaused(_ paused: Bool) {
        config.paused = paused
        try? config.save()
        clipboardMonitor?.isPaused = paused
        server?.isPaused = paused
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

    private func handleLocalClipboardPayload(_ payload: ClipboardPayload) {
        guard !config.paused, let server else { return }
        let clients = server.connectedClients()

        switch payload {
        case .text(let text, let sha256):
            server.sendText(text, sha256: sha256)

        case .image(let data, let mime, let filename, _):
            guard !clients.isEmpty else { return }
            let item = HUDConfirmItem(content: .image(data: data, filename: filename, mime: mime))
            popoverController?.showConfirm(item: item, clients: clients)

        case .file(let urls, let stagedData, let filename, let mime, let size, _):
            guard !clients.isEmpty else { return }
            if let stagedData {
                // Plain text >= 256 KB staged directly as clipboard.txt offer
                let targetIDs = Set(clients.map(\.id))
                _ = server.stageAndOffer(
                    kind: .file,
                    payload: .data(data: stagedData, filename: filename, mime: mime),
                    targetSessionIDs: targetIDs
                )
            } else {
                let item = HUDConfirmItem(
                    content: .file(urls: urls, stagedData: nil, filename: filename, mime: mime, size: size)
                )
                popoverController?.showConfirm(item: item, clients: clients)
            }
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
                for url in urls {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let fileSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                    let fileMime = ClipboardMonitor.mimeType(for: url)
                    if server.stageAndOffer(
                        kind: .file,
                        payload: .file(
                            url: url,
                            filename: url.lastPathComponent,
                            mime: fileMime,
                            size: fileSize,
                            deleteAfterCompletion: false
                        ),
                        targetSessionIDs: targetIDs
                    ) != nil {
                        didStage = true
                    }
                }
            }
        }

        if !didStage {
            popoverController?.hide()
        }
    }

    // MARK: - ServerEventHandler

    func serverDidUpdateClients(_ clients: [ConnectedClientInfo]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.menuBarController?.updateState(
                bindAddress: self.currentBindAddress,
                port: self.effectivePort(),
                isPaused: self.config.paused,
                clients: clients
            )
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
        await MainActor.run {
            switch request.command {
            case "status":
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

    private func buildControlResponse(ok: Bool, error: String? = nil) -> ControlResponse {
        currentMemoryBytes = ProcessMetrics.memoryFootprintBytes()
        return ControlResponse(
            ok: ok,
            paused: config.paused,
            host: config.hostName,
            bind: currentBindAddress,
            port: effectivePort(),
            pairingURI: currentPairingURI(),
            clients: server?.connectedClients() ?? [],
            memoryBytes: currentMemoryBytes,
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
        stopHTTPServer()
        controlServer?.stop()
    }

    private func shutdownAndTerminate() {
        cleanupResources()
        NSApp.terminate(nil)
    }
}
