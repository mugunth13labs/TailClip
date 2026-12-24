import AppKit
import Foundation

final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private var bindAddress: String?
    private var port: UInt16
    private var isPaused: Bool
    private var clients: [ConnectedClientInfo]
    private var memoryBytes: UInt64?
    private weak var memoryMenuItem: NSMenuItem?
    private var downloadsURL: URL
    private var plugins: [PluginStatusSummary] = []
    private var mountStatesByDeviceID: [UUID: PluginMountState] = [:]
    private var pluginChannel: PluginChannel = .dev
    private var appVersion: String
    private var appUpdateState: AppUpdateState = .idle

    var statusButton: NSStatusBarButton? {
        statusItem.button
    }

    var statusMenuItemTitle: String? {
        menu.items.first?.title
    }

    var menuItemTitles: [String] {
        menu.items.map(\.title)
    }

    var menuItems: [NSMenuItem] {
        menu.items
    }

    var onTogglePause: (() -> Void)?
    var onShowPairingQR: (() -> Void)?
    var onMenuWillOpen: (() -> Void)?
    var onMenuDidClose: (() -> Void)?
    var onOpenDownloads: (() -> Void)?
    var onQuit: (() -> Void)?
    var onBrowseDevice: ((UUID) -> Void)?
    var onUnmountDevice: ((UUID) -> Void)?
    var onUnmountAllDevices: (() -> Void)?
    var onBrowsePhotos: ((UUID) -> Void)?
    var onOpenPhotoExplorer: (() -> Void)?
    var onClearPhotoCache: (() -> Void)?
    var onInstallPlugin: ((String) -> Void)?
    var onUpdatePlugin: ((String) -> Void)?
    var onEnablePlugin: ((String) -> Void)?
    var onDisablePlugin: ((String) -> Void)?
    var onUninstallPlugin: ((String) -> Void)?
    var onCheckPluginUpdates: (() -> Void)?
    var onSetPluginChannel: ((PluginChannel) -> Void)?
    var onCheckAppUpdates: (() -> Void)?
    var onInstallAppUpdate: (() -> Void)?

    func updateAppUpdateState(_ state: AppUpdateState) {
        self.appUpdateState = state
        rebuildMenu()
    }

    init(
        bindAddress: String?,
        port: UInt16,
        isPaused: Bool,
        clients: [ConnectedClientInfo] = [],
        memoryBytes: UInt64? = nil,
        downloadsURL: URL,
        appVersion: String = AppUpdater.formattedAppVersion()
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.bindAddress = bindAddress
        self.port = port
        self.isPaused = isPaused
        self.clients = clients
        self.memoryBytes = memoryBytes
        self.downloadsURL = downloadsURL
        self.appVersion = appVersion
        super.init()

        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()
        rebuildMenu()
    }

    func updateState(
        bindAddress: String?,
        port: UInt16,
        isPaused: Bool,
        clients: [ConnectedClientInfo]
    ) {
        self.bindAddress = bindAddress
        self.port = port
        self.isPaused = isPaused
        self.clients = clients
        updateStatusIcon()
        rebuildMenu()
    }

    func updatePlugins(
        _ plugins: [PluginStatusSummary],
        mounts: [PluginMountState],
        channel: PluginChannel
    ) {
        self.plugins = plugins
        self.mountStatesByDeviceID = Dictionary(uniqueKeysWithValues: mounts.map { ($0.deviceID, $0) })
        self.pluginChannel = channel
        rebuildMenu()
    }

    func updateMemoryUsage(bytes: UInt64) {
        self.memoryBytes = bytes
        memoryMenuItem?.title = "Memory: \(ProcessMetrics.formattedMemory(bytes))"
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
        onMenuWillOpen?()
    }

    func menuDidClose(_ menu: NSMenu) {
        onMenuDidClose?()
    }

    func triggerShowPairingQR() {
        showQRClicked()
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let isDisconnected = bindAddress == nil || bindAddress?.isEmpty == true || clients.isEmpty
        let showPausedIcon = isPaused || isDisconnected
        let resourceBaseName = showPausedIcon ? "MenuBarIconPaused" : "MenuBarIcon"

        if let customImage = Self.loadBundledMenuBarIcon(named: resourceBaseName) {
            customImage.size = NSSize(width: 18, height: 18)
            customImage.isTemplate = true
            button.image = customImage
            button.appearsDisabled = false
        } else {
            let symbolName = showPausedIcon ? "pause.circle" : "doc.on.clipboard"
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "TailClip")
            image?.isTemplate = true
            button.image = image
            button.appearsDisabled = false
        }

        if isPaused {
            button.toolTip = "TailClip (Paused)"
        } else if bindAddress == nil || bindAddress?.isEmpty == true {
            button.toolTip = "TailClip (Tailscale required)"
        } else if clients.isEmpty {
            button.toolTip = "TailClip (Disconnected)"
        } else {
            button.toolTip = "TailClip (Connected)"
        }
    }

    private static func loadBundledMenuBarIcon(named baseName: String) -> NSImage? {
        if let named = Bundle.main.image(forResource: NSImage.Name(baseName)) {
            return (named.copy() as? NSImage) ?? named
        }
        if let url2x = Bundle.main.url(forResource: "\(baseName)@2x", withExtension: "png"),
           let img2x = NSImage(contentsOf: url2x) {
            return img2x
        }
        if let url1x = Bundle.main.url(forResource: baseName, withExtension: "png"),
           let img1x = NSImage(contentsOf: url1x) {
            return img1x
        }
        return nil
    }

    private var isFileExplorerPluginRunning: Bool {
        plugins.contains { $0.id == "file-explorer" && $0.running }
    }

    private var isPhotoExplorerPluginRunning: Bool {
        plugins.contains { $0.id == "photo-explorer" && $0.running }
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // Status header
        let statusText: String
        if let bind = bindAddress, !bind.isEmpty {
            if isPaused {
                statusText = "Paused (Listening on \(bind):\(port))"
            } else {
                statusText = "Listening on \(bind):\(port)"
            }
        } else {
            statusText = isPaused
                ? "Paused (Tailscale required — connect this Mac to Tailscale)"
                : "Tailscale required — connect this Mac to Tailscale"
        }

        let statusMenuItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        let memoryText: String
        if let memoryBytes {
            memoryText = "Memory: \(ProcessMetrics.formattedMemory(memoryBytes))"
        } else {
            memoryText = "Memory: --"
        }
        let memoryItem = NSMenuItem(title: memoryText, action: nil, keyEquivalent: "")
        memoryItem.isEnabled = false
        menu.addItem(memoryItem)
        self.memoryMenuItem = memoryItem

        menu.addItem(.separator())

        // Connected devices
        let devicesHeader = NSMenuItem(title: "Connected Devices (\(clients.count))", action: nil, keyEquivalent: "")
        devicesHeader.isEnabled = false
        menu.addItem(devicesHeader)

        if clients.isEmpty {
            let emptyItem = NSMenuItem(title: "  No Android devices connected", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            let fsPluginRunning = isFileExplorerPluginRunning
            let photoPluginRunning = isPhotoExplorerPluginRunning
            for client in clients {
                let freeSuffix: String
                if let free = client.freeBytes {
                    let formatted = ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file)
                    freeSuffix = " (\(formatted) free)"
                } else {
                    freeSuffix = ""
                }
                let item = NSMenuItem(title: "  • \(client.name)\(freeSuffix)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)

                let mountState = mountStatesByDeviceID[client.id]
                let isMounted = mountState?.mounted == true
                if isMounted || (client.supportsFileExplorer && fsPluginRunning) {
                    let browseItem = NSMenuItem(
                        title: isPaused ? "      Browse in Finder (Paused)" : "      Browse in Finder",
                        action: isPaused ? nil : #selector(browseDeviceClicked(_:)),
                        keyEquivalent: ""
                    )
                    if !isPaused {
                        browseItem.target = self
                        browseItem.representedObject = client.id
                    }
                    browseItem.isEnabled = !isPaused
                    menu.addItem(browseItem)

                    if isMounted {
                        let unmountItem = NSMenuItem(
                            title: "      Unmount",
                            action: #selector(unmountDeviceClicked(_:)),
                            keyEquivalent: ""
                        )
                        unmountItem.target = self
                        unmountItem.representedObject = client.id
                        menu.addItem(unmountItem)
                    }
                }

                if client.supportsPhotoExplorer && photoPluginRunning {
                    let browsePhotosItem = NSMenuItem(
                        title: isPaused ? "      Browse Photos (Paused)" : "      Browse Photos",
                        action: isPaused ? nil : #selector(browsePhotosClicked(_:)),
                        keyEquivalent: ""
                    )
                    if !isPaused {
                        browsePhotosItem.target = self
                        browsePhotosItem.representedObject = client.id
                    }
                    browsePhotosItem.isEnabled = !isPaused
                    menu.addItem(browsePhotosItem)
                }
            }
        }

        menu.addItem(.separator())

        let pauseTitle = isPaused ? "Resume TailClip" : "Pause TailClip"
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePauseClicked), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let qrItem = NSMenuItem(title: "Show Pairing QR…", action: #selector(showQRClicked), keyEquivalent: "q")
        qrItem.keyEquivalentModifierMask = [.command, .shift]
        qrItem.target = self
        menu.addItem(qrItem)

        let downloadsItem = NSMenuItem(title: "Open Downloads", action: #selector(openDownloadsClicked), keyEquivalent: "o")
        downloadsItem.target = self
        menu.addItem(downloadsItem)

        let pluginsItem = NSMenuItem(title: "Plugins", action: nil, keyEquivalent: "")
        pluginsItem.submenu = buildPluginsSubmenu()
        menu.addItem(pluginsItem)

        menu.addItem(.separator())

        let appVersionItem = NSMenuItem(title: "App Version: \(appVersion)", action: nil, keyEquivalent: "")
        let appVersionSubmenu = NSMenu(title: "App Version")

        switch appUpdateState {
        case .idle:
            let checkItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkAppUpdatesClicked), keyEquivalent: "")
            checkItem.target = self
            appVersionSubmenu.addItem(checkItem)
        case .checking:
            let checkingItem = NSMenuItem(title: "Checking for Updates…", action: nil, keyEquivalent: "")
            checkingItem.isEnabled = false
            appVersionSubmenu.addItem(checkingItem)
        case .upToDate:
            let upToDateItem = NSMenuItem(title: "Up to Date (\(appVersion))", action: nil, keyEquivalent: "")
            upToDateItem.isEnabled = false
            appVersionSubmenu.addItem(upToDateItem)
            appVersionSubmenu.addItem(.separator())
            let checkItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkAppUpdatesClicked), keyEquivalent: "")
            checkItem.target = self
            appVersionSubmenu.addItem(checkItem)
        case .available(let candidate):
            let installItem = NSMenuItem(
                title: "Install Update v\(candidate.manifest.version) (\(candidate.manifest.buildNumber))…",
                action: #selector(installAppUpdateClicked),
                keyEquivalent: ""
            )
            installItem.target = self
            appVersionSubmenu.addItem(installItem)
            appVersionSubmenu.addItem(.separator())
            let checkItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkAppUpdatesClicked), keyEquivalent: "")
            checkItem.target = self
            appVersionSubmenu.addItem(checkItem)
        case .downloading:
            let downloadingItem = NSMenuItem(title: "Downloading Update…", action: nil, keyEquivalent: "")
            downloadingItem.isEnabled = false
            appVersionSubmenu.addItem(downloadingItem)
        case .installing:
            let installingItem = NSMenuItem(title: "Installing Update…", action: nil, keyEquivalent: "")
            installingItem.isEnabled = false
            appVersionSubmenu.addItem(installingItem)
        case .failed(let err):
            let failItem = NSMenuItem(title: "Update Failed: \(err)", action: nil, keyEquivalent: "")
            failItem.isEnabled = false
            appVersionSubmenu.addItem(failItem)
            appVersionSubmenu.addItem(.separator())
            let checkItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkAppUpdatesClicked), keyEquivalent: "")
            checkItem.target = self
            appVersionSubmenu.addItem(checkItem)
        }

        appVersionItem.submenu = appVersionSubmenu
        menu.addItem(appVersionItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit TailClip", action: #selector(quitClicked), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func buildPluginsSubmenu() -> NSMenu {
        let submenu = NSMenu(title: "Plugins")

        if plugins.isEmpty {
            let emptyItem = NSMenuItem(title: "No plugins found (Check for Updates)", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            submenu.addItem(emptyItem)
        } else {
            for plugin in plugins {
                let statusBadge: String
                if !plugin.isInstalled {
                    statusBadge = "Available"
                } else if plugin.hasUpdate {
                    statusBadge = "v\(plugin.installedVersion ?? "") • Update Available"
                } else if !plugin.enabled {
                    statusBadge = "v\(plugin.installedVersion ?? "") • Disabled"
                } else if plugin.running {
                    statusBadge = "v\(plugin.installedVersion ?? "") • Running"
                } else {
                    statusBadge = "v\(plugin.installedVersion ?? "") • Stopped"
                }

                let pluginItem = NSMenuItem(title: "\(plugin.name) (\(statusBadge))", action: nil, keyEquivalent: "")
                let pluginMenu = NSMenu(title: plugin.name)

                if !plugin.isInstalled {
                    let installItem = NSMenuItem(
                        title: "Install from GitHub",
                        action: #selector(installPluginClicked(_:)),
                        keyEquivalent: ""
                    )
                    installItem.target = self
                    installItem.representedObject = plugin.id
                    pluginMenu.addItem(installItem)
                } else {
                    if plugin.hasUpdate, let available = plugin.availableVersion {
                        let updateItem = NSMenuItem(
                            title: "Update to v\(available)",
                            action: #selector(updatePluginClicked(_:)),
                            keyEquivalent: ""
                        )
                        updateItem.target = self
                        updateItem.representedObject = plugin.id
                        pluginMenu.addItem(updateItem)
                    }

                    if plugin.enabled {
                        let disableItem = NSMenuItem(
                            title: "Disable",
                            action: #selector(disablePluginClicked(_:)),
                            keyEquivalent: ""
                        )
                        disableItem.target = self
                        disableItem.representedObject = plugin.id
                        pluginMenu.addItem(disableItem)
                    } else {
                        let enableItem = NSMenuItem(
                            title: "Enable",
                            action: #selector(enablePluginClicked(_:)),
                            keyEquivalent: ""
                        )
                        enableItem.target = self
                        enableItem.representedObject = plugin.id
                        pluginMenu.addItem(enableItem)
                    }

                    if plugin.id == "file-explorer" && !mountStatesByDeviceID.isEmpty {
                        let unmountAllItem = NSMenuItem(
                            title: "Unmount All Devices",
                            action: #selector(unmountAllDevicesClicked),
                            keyEquivalent: ""
                        )
                        unmountAllItem.target = self
                        pluginMenu.addItem(unmountAllItem)
                    }

                    if plugin.id == "photo-explorer" {
                        if plugin.running {
                            let openPhotoItem = NSMenuItem(
                                title: "Open Photo Explorer",
                                action: #selector(openPhotoExplorerClicked),
                                keyEquivalent: ""
                            )
                            openPhotoItem.target = self
                            pluginMenu.addItem(openPhotoItem)
                        }

                        let clearCacheItem = NSMenuItem(
                            title: "Clear Photo Cache",
                            action: #selector(clearPhotoCacheClicked),
                            keyEquivalent: ""
                        )
                        clearCacheItem.target = self
                        pluginMenu.addItem(clearCacheItem)
                    }

                    pluginMenu.addItem(.separator())

                    let uninstallItem = NSMenuItem(
                        title: "Uninstall",
                        action: #selector(uninstallPluginClicked(_:)),
                        keyEquivalent: ""
                    )
                    uninstallItem.target = self
                    uninstallItem.representedObject = plugin.id
                    pluginMenu.addItem(uninstallItem)
                }

                pluginItem.submenu = pluginMenu
                submenu.addItem(pluginItem)
            }
        }

        submenu.addItem(.separator())

        let checkUpdatesItem = NSMenuItem(
            title: "Check for Plugin Updates",
            action: #selector(checkPluginUpdatesClicked),
            keyEquivalent: ""
        )
        checkUpdatesItem.target = self
        submenu.addItem(checkUpdatesItem)

        let channelItem = NSMenuItem(title: "Release Channel", action: nil, keyEquivalent: "")
        let channelMenu = NSMenu(title: "Release Channel")

        let stableItem = NSMenuItem(
            title: "Stable",
            action: #selector(selectStableChannelClicked),
            keyEquivalent: ""
        )
        stableItem.target = self
        stableItem.state = pluginChannel == .stable ? .on : .off
        channelMenu.addItem(stableItem)

        let devItem = NSMenuItem(
            title: "Dev (Pre-releases)",
            action: #selector(selectDevChannelClicked),
            keyEquivalent: ""
        )
        devItem.target = self
        devItem.state = pluginChannel == .dev ? .on : .off
        channelMenu.addItem(devItem)

        channelItem.submenu = channelMenu
        submenu.addItem(channelItem)

        return submenu
    }

    @objc private func togglePauseClicked() {
        onTogglePause?()
    }

    @objc private func showQRClicked() {
        onShowPairingQR?()
    }

    @objc private func openDownloadsClicked() {
        if let onOpenDownloads {
            onOpenDownloads()
        } else {
            NSWorkspace.shared.open(downloadsURL)
        }
    }

    @objc private func browseDeviceClicked(_ sender: NSMenuItem) {
        guard let deviceID = sender.representedObject as? UUID else { return }
        onBrowseDevice?(deviceID)
    }

    @objc private func unmountDeviceClicked(_ sender: NSMenuItem) {
        guard let deviceID = sender.representedObject as? UUID else { return }
        onUnmountDevice?(deviceID)
    }

    @objc private func unmountAllDevicesClicked() {
        onUnmountAllDevices?()
    }

    @objc private func installPluginClicked(_ sender: NSMenuItem) {
        guard let pluginID = sender.representedObject as? String else { return }
        onInstallPlugin?(pluginID)
    }

    @objc private func updatePluginClicked(_ sender: NSMenuItem) {
        guard let pluginID = sender.representedObject as? String else { return }
        onUpdatePlugin?(pluginID)
    }

    @objc private func enablePluginClicked(_ sender: NSMenuItem) {
        guard let pluginID = sender.representedObject as? String else { return }
        onEnablePlugin?(pluginID)
    }

    @objc private func disablePluginClicked(_ sender: NSMenuItem) {
        guard let pluginID = sender.representedObject as? String else { return }
        onDisablePlugin?(pluginID)
    }

    @objc private func uninstallPluginClicked(_ sender: NSMenuItem) {
        guard let pluginID = sender.representedObject as? String else { return }
        onUninstallPlugin?(pluginID)
    }

    @objc private func checkPluginUpdatesClicked() {
        onCheckPluginUpdates?()
    }

    @objc private func checkAppUpdatesClicked() {
        onCheckAppUpdates?()
    }

    @objc private func installAppUpdateClicked() {
        onInstallAppUpdate?()
    }

    @objc private func selectStableChannelClicked() {
        onSetPluginChannel?(.stable)
    }

    @objc private func selectDevChannelClicked() {
        onSetPluginChannel?(.dev)
    }

    @objc private func browsePhotosClicked(_ sender: NSMenuItem) {
        guard let deviceID = sender.representedObject as? UUID else { return }
        onBrowsePhotos?(deviceID)
    }

    @objc private func openPhotoExplorerClicked() {
        onOpenPhotoExplorer?()
    }

    @objc private func clearPhotoCacheClicked() {
        onClearPhotoCache?()
    }

    @objc private func quitClicked() {
        if let onQuit {
            onQuit()
        } else {
            NSApp.terminate(nil)
        }
    }
}
