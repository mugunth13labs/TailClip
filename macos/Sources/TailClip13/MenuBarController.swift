import AppKit
import Foundation

final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var qrPopover: NSPopover?
    private weak var qrImageView: NSImageView?
    private weak var qrURILabel: NSTextField?

    private var bindAddress: String?
    private var port: UInt16
    private var isPaused: Bool
    private var clients: [ConnectedClientInfo]
    private var memoryBytes: UInt64?
    private weak var memoryMenuItem: NSMenuItem?
    private var pairingURIProvider: () -> String
    private var downloadsURL: URL

    var onTogglePause: (() -> Void)?
    var onRotateToken: (() -> String)?
    var onOpenDownloads: (() -> Void)?
    var onQuit: (() -> Void)?

    init(
        bindAddress: String?,
        port: UInt16,
        isPaused: Bool,
        clients: [ConnectedClientInfo] = [],
        memoryBytes: UInt64? = nil,
        downloadsURL: URL,
        pairingURIProvider: @escaping () -> String
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.bindAddress = bindAddress
        self.port = port
        self.isPaused = isPaused
        self.clients = clients
        self.memoryBytes = memoryBytes
        self.downloadsURL = downloadsURL
        self.pairingURIProvider = pairingURIProvider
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
        } else if isDisconnected {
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
            statusText = isPaused ? "Status: Paused (Waiting for Tailscale)" : "Status: Waiting for Tailscale"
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

    @objc private func showQRClicked() {
        guard let button = statusItem.button else { return }

        if let popover = qrPopover, popover.isShown {
            popover.performClose(nil)
            return
        }

        let uri = pairingURIProvider()
        let vc = NSViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 340))

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "Scan with TailClip13 Android")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)

        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.image = QRGenerator.nsImage(for: uri, scale: 8)
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 8
        imageView.layer?.masksToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: 210),
            imageView.heightAnchor.constraint(equalToConstant: 210)
        ])
        self.qrImageView = imageView

        let uriLabel = NSTextField(wrappingLabelWithString: uri)
        uriLabel.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        uriLabel.textColor = .secondaryLabelColor
        uriLabel.isSelectable = true
        uriLabel.maximumNumberOfLines = 3
        uriLabel.preferredMaxLayoutWidth = 248
        self.qrURILabel = uriLabel

        let copyButton = NSButton(title: "Copy Pairing URI", target: self, action: #selector(copyPairingURIClicked))
        copyButton.bezelStyle = .rounded

        let rotateButton = NSButton(title: "Rotate Token", target: self, action: #selector(rotateTokenClicked))
        rotateButton.bezelStyle = .rounded

        let buttonRow = NSStackView(views: [copyButton, rotateButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(imageView)
        stack.addArrangedSubview(uriLabel)
        stack.addArrangedSubview(buttonRow)

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16)
        ])

        vc.view = container

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 280, height: 340)
        popover.contentViewController = vc
        self.qrPopover = popover

        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func copyPairingURIClicked() {
        let uri = pairingURIProvider()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(uri, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    @objc private func rotateTokenClicked() {
        guard let newURI = onRotateToken?() else { return }
        qrImageView?.image = QRGenerator.nsImage(for: newURI, scale: 8)
        qrURILabel?.stringValue = newURI
    }
}
