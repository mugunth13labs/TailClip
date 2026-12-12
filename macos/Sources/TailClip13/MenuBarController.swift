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

    var statusButton: NSStatusBarButton? {
        statusItem.button
    }

    var statusMenuItemTitle: String? {
        menu.items.first?.title
    }

    var menuItemTitles: [String] {
        menu.items.map(\.title)
    }

    var onTogglePause: (() -> Void)?
    var onShowPairingQR: (() -> Void)?
    var onMenuWillOpen: (() -> Void)?
    var onMenuDidClose: (() -> Void)?
    var onOpenDownloads: (() -> Void)?
    var onQuit: (() -> Void)?

    init(
        bindAddress: String?,
        port: UInt16,
        isPaused: Bool,
        clients: [ConnectedClientInfo] = [],
        memoryBytes: UInt64? = nil,
        downloadsURL: URL
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.bindAddress = bindAddress
        self.port = port
        self.isPaused = isPaused
        self.clients = clients
        self.memoryBytes = memoryBytes
        self.downloadsURL = downloadsURL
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
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "TailClip13")
            image?.isTemplate = true
            button.image = image
            button.appearsDisabled = false
        }

        if isPaused {
            button.toolTip = "TailClip13 (Paused)"
        } else if bindAddress == nil || bindAddress?.isEmpty == true {
            button.toolTip = "TailClip13 (Tailscale required)"
        } else if clients.isEmpty {
            button.toolTip = "TailClip13 (Disconnected)"
        } else {
            button.toolTip = "TailClip13 (Connected)"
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
            }
        }

        menu.addItem(.separator())

        let pauseTitle = isPaused ? "Resume Sync" : "Pause Sync"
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

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit TailClip13", action: #selector(quitClicked), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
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

    @objc private func quitClicked() {
        if let onQuit {
            onQuit()
        } else {
            NSApp.terminate(nil)
        }
    }
}
