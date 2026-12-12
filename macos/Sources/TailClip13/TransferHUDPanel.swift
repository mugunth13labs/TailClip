import AppKit
import Carbon
import Foundation

struct HUDConfirmItem: Sendable {
    enum Content: Sendable {
        case image(data: Data, filename: String, mime: String)
        case file(urls: [URL], stagedData: Data?, filename: String, mime: String, size: UInt64)
    }

    let content: Content

    var filename: String {
        switch content {
        case .image(_, let filename, _):
            return filename
        case .file(_, _, let filename, _, _):
            return filename
        }
    }

    var size: UInt64 {
        switch content {
        case .image(let data, _, _):
            return UInt64(data.count)
        case .file(_, _, _, _, let size):
            return size
        }
    }
}

enum HUDTargetSelection: Sendable {
    case all(clients: [ConnectedClientInfo])
    case single(client: ConnectedClientInfo)

    var targetKey: String {
        switch self {
        case .all:
            return "All"
        case .single(let client):
            return client.name
        }
    }

    var sessionIDs: Set<UUID> {
        switch self {
        case .all(let clients):
            return Set(clients.map(\.id))
        case .single(let client):
            return [client.id]
        }
    }
}

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class HoverTrackingEffectView: NSVisualEffectView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

final class TransferHUDPanel: NSObject {
    private enum State {
        case hidden
        case confirm(item: HUDConfirmItem, clients: [ConnectedClientInfo])
        case progress(TransferProgress)
        case toast(TransferOutcome)
    }

    private static let headroomBytes: UInt64 = 52_428_800 // 50 MB
    private static let confirmTimeoutSeconds: TimeInterval = 5.0
    private static let toastTimeoutSeconds: TimeInterval = 2.5
    private static let progressThrottleSeconds: TimeInterval = 0.1
    private static let panelWidth: CGFloat = 340
    private static let hotKeySignature: OSType = 0x5443_3133 // 'TC13'

    private let panel: NonActivatingHUDPanel
    private let effectView: HoverTrackingEffectView
    private let contentStack: NSStackView

    private var state: State = .hidden
    private var targetOptions: [HUDTargetSelection] = []
    private var selectedTargetIndex: Int = 0
    private var lastTargetDeviceName: String?

    private var isHovering: Bool = false
    private var confirmTimer: Timer?
    private var confirmRemaining: TimeInterval = TransferHUDPanel.confirmTimeoutSeconds
    private var confirmLastTick: Date?

    private var toastTimer: Timer?

    private var lastProgressRenderDate: Date = .distantPast
    private var lastRenderedProgressID: UUID?
    private var pendingProgress: TransferProgress?
    private var progressThrottleWorkItem: DispatchWorkItem?

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var hotKeyHandlerRef: EventHandlerRef?

    // UI elements for reuse across renders
    private let confirmThumbnailView = NSImageView()
    private let confirmTitleLabel = NSTextField(labelWithString: "")
    private let confirmSubtitleLabel = NSTextField(labelWithString: "")
    private let prevDeviceButton = NSButton(title: "◀", target: nil, action: nil)
    private let nextDeviceButton = NSButton(title: "▶", target: nil, action: nil)
    private let deviceTitleLabel = NSTextField(labelWithString: "")
    private let spaceWarningLabel = NSTextField(labelWithString: "")
    private let hotkeyHintLabel = NSTextField(labelWithString: "⌃⇧←/→ switch • ⌃⇧↩ send")
    private let dismissButton = NSButton(title: "Dismiss", target: nil, action: nil)
    private let sendButton = NSButton(title: "Send ⌃⇧↩", target: nil, action: nil)

    private let progressHeaderLabel = NSTextField(labelWithString: "")
    private let progressDetailLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let progressMetricsLabel = NSTextField(labelWithString: "")
    private let cancelProgressButton = NSButton(title: "Cancel", target: nil, action: nil)

    private let toastIconView = NSImageView()
    private let toastTitleLabel = NSTextField(labelWithString: "")
    private let toastMessageLabel = NSTextField(labelWithString: "")

    var onConfirmSend: ((HUDConfirmItem, HUDTargetSelection) -> Void)?
    var onCancelTransfer: ((UUID) -> Void)?
    var onRememberTargetName: ((String) -> Void)?

    init(lastTargetDeviceName: String? = nil) {
        self.lastTargetDeviceName = lastTargetDeviceName

        let initialRect = NSRect(x: 0, y: 0, width: Self.panelWidth, height: 150)
        self.panel = NonActivatingHUDPanel(
            contentRect: initialRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        self.effectView = HoverTrackingEffectView(frame: initialRect)
        self.contentStack = NSStackView()

        super.init()
        configurePanel()
        configureSubviews()
    }

    deinit {
        confirmTimer?.invalidate()
        toastTimer?.invalidate()
        progressThrottleWorkItem?.cancel()
        unregisterHotKeys()
    }

    func updateLastTargetDeviceName(_ name: String?) {
        lastTargetDeviceName = name
    }

    func showConfirm(item: HUDConfirmItem, clients: [ConnectedClientInfo]) {
        guard !clients.isEmpty else { return }
        toastTimer?.invalidate()
        toastTimer = nil
        progressThrottleWorkItem?.cancel()
        progressThrottleWorkItem = nil
        pendingProgress = nil

        state = .confirm(item: item, clients: clients)
        rebuildTargetOptions(clients: clients, preferredName: lastTargetDeviceName)
        renderConfirm(item: item)
        registerHotKeys()
        resetConfirmAutoDismiss()
        positionAndShowPanel()
    }

    func updateConnectedClients(_ clients: [ConnectedClientInfo]) {
        guard case .confirm(let item, _) = state else { return }
        if clients.isEmpty {
            hide()
            return
        }
        let currentKey = currentSelection?.targetKey ?? lastTargetDeviceName
        state = .confirm(item: item, clients: clients)
        rebuildTargetOptions(clients: clients, preferredName: currentKey)
        renderConfirm(item: item)
        positionAndShowPanel()
    }

    func showProgress(_ progress: TransferProgress) {
        unregisterHotKeys()
        confirmTimer?.invalidate()
        confirmTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil

        state = .progress(progress)
        pendingProgress = progress

        let now = Date()
        let isNewTransfer = progress.transferID != lastRenderedProgressID
        let isComplete = progress.totalBytes > 0 && progress.bytesTransferred >= progress.totalBytes
        let elapsed = now.timeIntervalSince(lastProgressRenderDate)

        if isNewTransfer || isComplete || elapsed >= Self.progressThrottleSeconds {
            progressThrottleWorkItem?.cancel()
            progressThrottleWorkItem = nil
            renderProgressNow(progress)
        } else if progressThrottleWorkItem == nil {
            let delay = max(0.01, Self.progressThrottleSeconds - elapsed)
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.progressThrottleWorkItem = nil
                if case .progress = self.state, let latest = self.pendingProgress {
                    self.renderProgressNow(latest)
                }
            }
            progressThrottleWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    func showOutcome(_ outcome: TransferOutcome) {
        unregisterHotKeys()
        confirmTimer?.invalidate()
        confirmTimer = nil
        progressThrottleWorkItem?.cancel()
        progressThrottleWorkItem = nil
        pendingProgress = nil
        lastRenderedProgressID = nil

        state = .toast(outcome)
        renderToast(outcome)
        positionAndShowPanel()

        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: Self.toastTimeoutSeconds, repeats: false) { [weak self] _ in
            self?.fadeOutAndHide()
        }
    }

    func hide() {
        unregisterHotKeys()
        confirmTimer?.invalidate()
        confirmTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil
        progressThrottleWorkItem?.cancel()
        progressThrottleWorkItem = nil
        pendingProgress = nil
        lastRenderedProgressID = nil
        state = .hidden
        panel.orderOut(nil)
        panel.alphaValue = 1.0
    }

    // MARK: - Configuration

    static func roundedMaskImage(cornerRadius: CGFloat) -> NSImage {
        let side = cornerRadius * 2 + 1
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: cornerRadius,
            left: cornerRadius,
            bottom: cornerRadius,
            right: cornerRadius
        )
        image.resizingMode = .stretch
        return image
    }

    private func configurePanel() {
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false

        let cornerRadius: CGFloat = 14
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.maskImage = Self.roundedMaskImage(cornerRadius: cornerRadius)
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = cornerRadius
        effectView.layer?.cornerCurve = .circular
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        effectView.onHoverChanged = { [weak self] hovering in
            self?.handleHoverChanged(hovering)
        }

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        effectView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 14),
            contentStack.bottomAnchor.constraint(equalTo: effectView.bottomAnchor, constant: -14),
            contentStack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 14),
            contentStack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -14),
            contentStack.widthAnchor.constraint(equalToConstant: Self.panelWidth - 28)
        ])

        panel.contentView = effectView
    }

    private func configureSubviews() {
        confirmThumbnailView.imageScaling = .scaleProportionallyUpOrDown
        confirmThumbnailView.wantsLayer = true
        confirmThumbnailView.layer?.cornerRadius = 8
        confirmThumbnailView.layer?.masksToBounds = true
        confirmThumbnailView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            confirmThumbnailView.widthAnchor.constraint(equalToConstant: 44),
            confirmThumbnailView.heightAnchor.constraint(equalToConstant: 44)
        ])

        confirmTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        confirmTitleLabel.lineBreakMode = .byTruncatingMiddle
        confirmTitleLabel.maximumNumberOfLines = 1

        confirmSubtitleLabel.font = .systemFont(ofSize: 11, weight: .regular)
        confirmSubtitleLabel.textColor = .secondaryLabelColor

        prevDeviceButton.bezelStyle = .rounded
        prevDeviceButton.controlSize = .small
        prevDeviceButton.target = self
        prevDeviceButton.action = #selector(prevDeviceClicked)

        nextDeviceButton.bezelStyle = .rounded
        nextDeviceButton.controlSize = .small
        nextDeviceButton.target = self
        nextDeviceButton.action = #selector(nextDeviceClicked)

        deviceTitleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        deviceTitleLabel.alignment = .center
        deviceTitleLabel.lineBreakMode = .byTruncatingTail

        spaceWarningLabel.font = .systemFont(ofSize: 11, weight: .regular)
        spaceWarningLabel.lineBreakMode = .byTruncatingTail

        hotkeyHintLabel.font = .systemFont(ofSize: 10, weight: .regular)
        hotkeyHintLabel.textColor = .tertiaryLabelColor

        dismissButton.bezelStyle = .rounded
        dismissButton.controlSize = .regular
        dismissButton.target = self
        dismissButton.action = #selector(dismissClicked)

        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .regular
        sendButton.bezelColor = .controlAccentColor
        sendButton.target = self
        sendButton.action = #selector(sendClicked)

        progressHeaderLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        progressDetailLabel.font = .systemFont(ofSize: 11, weight: .regular)
        progressDetailLabel.textColor = .secondaryLabelColor
        progressDetailLabel.lineBreakMode = .byTruncatingMiddle

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        progressMetricsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        progressMetricsLabel.textColor = .secondaryLabelColor

        cancelProgressButton.bezelStyle = .rounded
        cancelProgressButton.controlSize = .small
        cancelProgressButton.target = self
        cancelProgressButton.action = #selector(cancelProgressClicked)

        toastIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toastIconView.widthAnchor.constraint(equalToConstant: 24),
            toastIconView.heightAnchor.constraint(equalToConstant: 24)
        ])

        toastTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        toastTitleLabel.lineBreakMode = .byTruncatingMiddle
        toastMessageLabel.font = .systemFont(ofSize: 11, weight: .regular)
        toastMessageLabel.textColor = .secondaryLabelColor
        toastMessageLabel.lineBreakMode = .byTruncatingTail
    }

    // MARK: - Rendering

    private func clearStack() {
        for view in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func renderConfirm(item: HUDConfirmItem) {
        clearStack()

        // Header row: thumbnail + filename + size
        confirmTitleLabel.stringValue = item.filename
        let formattedSize = ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)
        switch item.content {
        case .image(let data, _, _):
            confirmThumbnailView.image = NSImage(data: data)
                ?? NSImage(systemSymbolName: "photo", accessibilityDescription: "Image")
            confirmSubtitleLabel.stringValue = "Image • \(formattedSize)"
        case .file(let urls, _, _, _, _):
            if let firstURL = urls.first {
                confirmThumbnailView.image = NSWorkspace.shared.icon(forFile: firstURL.path)
            } else {
                confirmThumbnailView.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: "File")
            }
            let prefix = urls.count > 1 ? "\(urls.count) files • " : ""
            confirmSubtitleLabel.stringValue = "\(prefix)\(formattedSize)"
        }

        let titleCol = NSStackView(views: [confirmTitleLabel, confirmSubtitleLabel])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2

        let headerRow = NSStackView(views: [confirmThumbnailView, titleCol])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        contentStack.addArrangedSubview(headerRow)

        // Device chooser row
        let hasMultiple = targetOptions.count > 1
        prevDeviceButton.isHidden = !hasMultiple
        nextDeviceButton.isHidden = !hasMultiple
        hotkeyHintLabel.stringValue = hasMultiple ? "⌃⇧←/→ switch • ⌃⇧↩ send" : "⌃⇧↩ send"

        let chooserRow = NSStackView(views: [prevDeviceButton, deviceTitleLabel, nextDeviceButton])
        chooserRow.orientation = .horizontal
        chooserRow.alignment = .centerY
        chooserRow.distribution = .fill
        chooserRow.spacing = 8
        deviceTitleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        contentStack.addArrangedSubview(chooserRow)
        chooserRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        updateSelectedTargetLabels(itemSize: item.size)
        contentStack.addArrangedSubview(spaceWarningLabel)

        // Footer row: hint + Dismiss / Send
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actionsRow = NSStackView(views: [hotkeyHintLabel, spacer, dismissButton, sendButton])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8
        contentStack.addArrangedSubview(actionsRow)
        actionsRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }

    private func updateSelectedTargetLabels(itemSize: UInt64) {
        guard let selection = currentSelection else { return }
        let required = itemSize &+ Self.headroomBytes

        switch selection {
        case .all(let clients):
            deviceTitleLabel.stringValue = "All (\(clients.count))"
            let lowClients = clients.filter { client in
                if let free = client.freeBytes {
                    return free < required
                }
                return false
            }
            if !lowClients.isEmpty {
                let names = lowClients.map(\.name).joined(separator: ", ")
                spaceWarningLabel.stringValue = "⚠ Low space on \(names)"
                spaceWarningLabel.textColor = .systemOrange
            } else {
                spaceWarningLabel.stringValue = "Send to all \(clients.count) connected devices"
                spaceWarningLabel.textColor = .secondaryLabelColor
            }

        case .single(let client):
            deviceTitleLabel.stringValue = client.name
            if let free = client.freeBytes {
                let freeText = ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file)
                if free < required {
                    spaceWarningLabel.stringValue = "⚠ Low space on \(client.name) (\(freeText) free)"
                    spaceWarningLabel.textColor = .systemOrange
                } else {
                    spaceWarningLabel.stringValue = "\(freeText) free on \(client.name)"
                    spaceWarningLabel.textColor = .secondaryLabelColor
                }
            } else {
                spaceWarningLabel.stringValue = "Ready to send to \(client.name)"
                spaceWarningLabel.textColor = .secondaryLabelColor
            }
        }
    }

    private func renderProgressNow(_ progress: TransferProgress) {
        lastProgressRenderDate = Date()
        lastRenderedProgressID = progress.transferID

        clearStack()

        let arrow = progress.direction == .upload ? "↑ Sending" : "↓ Receiving"
        progressHeaderLabel.stringValue = arrow
        progressDetailLabel.stringValue = "\(progress.filename) • \(progress.deviceName)"

        let total = max(progress.totalBytes, 1)
        let clampedBytes = min(progress.bytesTransferred, total)
        let fraction = Double(clampedBytes) / Double(total)
        let pct = Int((fraction * 100.0).rounded())
        progressBar.doubleValue = fraction * 100.0

        let sentMB = Double(clampedBytes) / 1_048_576.0
        let totalMB = Double(progress.totalBytes) / 1_048_576.0
        progressMetricsLabel.stringValue = String(format: "%d%%  •  %.1f / %.1f MB", pct, sentMB, totalMB)

        contentStack.addArrangedSubview(progressHeaderLabel)
        contentStack.addArrangedSubview(progressDetailLabel)
        contentStack.addArrangedSubview(progressBar)
        progressBar.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerRow = NSStackView(views: [progressMetricsLabel, spacer, cancelProgressButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        contentStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        positionAndShowPanel()
    }

    private func renderToast(_ outcome: TransferOutcome) {
        clearStack()

        if outcome.success {
            toastIconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Success")
            toastIconView.contentTintColor = .systemGreen
            toastTitleLabel.stringValue = outcome.direction == .upload
                ? "Sent \(outcome.filename)"
                : "Received \(outcome.filename)"
        } else {
            toastIconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Error")
            toastIconView.contentTintColor = .systemOrange
            toastTitleLabel.stringValue = outcome.direction == .upload
                ? "Send Failed"
                : "Receive Failed"
        }

        toastMessageLabel.stringValue = outcome.message.isEmpty ? outcome.deviceName : outcome.message

        let textCol = NSStackView(views: [toastTitleLabel, toastMessageLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 2

        let row = NSStackView(views: [toastIconView, textCol])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        contentStack.addArrangedSubview(row)
    }

    private func positionAndShowPanel() {
        effectView.layoutSubtreeIfNeeded()
        let fittingSize = effectView.fittingSize
        let width = Self.panelWidth
        let height = max(72, fittingSize.height)

        let mouse = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if let screen = targetScreen {
            let visible = screen.visibleFrame
            let origin = NSPoint(
                x: visible.maxX - width - 16,
                y: visible.maxY - height - 16
            )
            panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        } else {
            panel.setContentSize(NSSize(width: width, height: height))
        }

        panel.invalidateShadow()
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    private func fadeOutAndHide() {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if case .toast = self.state {
                    self.hide()
                }
            }
        })
    }

    // MARK: - Device Cycling & Confirm Timer

    private var currentSelection: HUDTargetSelection? {
        guard !targetOptions.isEmpty else { return nil }
        let idx = max(0, min(selectedTargetIndex, targetOptions.count - 1))
        return targetOptions[idx]
    }

    private func rebuildTargetOptions(clients: [ConnectedClientInfo], preferredName: String?) {
        if clients.count > 1 {
            targetOptions = [.all(clients: clients)] + clients.map { .single(client: $0) }
        } else if let only = clients.first {
            targetOptions = [.single(client: only)]
        } else {
            targetOptions = []
        }

        if let preferredName {
            if let idx = targetOptions.firstIndex(where: { $0.targetKey == preferredName }) {
                selectedTargetIndex = idx
                return
            }
        }
        selectedTargetIndex = 0
    }

    private func cycleDevice(delta: Int) {
        guard case .confirm(let item, _) = state, !targetOptions.isEmpty else { return }
        let count = targetOptions.count
        selectedTargetIndex = (selectedTargetIndex + delta % count + count) % count
        updateSelectedTargetLabels(itemSize: item.size)
        resetConfirmAutoDismiss()
    }

    private func resetConfirmAutoDismiss() {
        confirmRemaining = Self.confirmTimeoutSeconds
        confirmLastTick = Date()
        scheduleConfirmTimerIfNotHovering()
    }

    private func scheduleConfirmTimerIfNotHovering() {
        confirmTimer?.invalidate()
        confirmTimer = nil
        guard !isHovering, case .confirm = state else { return }
        confirmLastTick = Date()
        confirmTimer = Timer.scheduledTimer(withTimeInterval: confirmRemaining, repeats: false) { [weak self] _ in
            guard let self else { return }
            if case .confirm = self.state {
                self.hide()
            }
        }
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovering = hovering
        guard case .confirm = state else { return }
        if hovering {
            if let last = confirmLastTick {
                confirmRemaining = max(1.0, confirmRemaining - Date().timeIntervalSince(last))
            }
            confirmTimer?.invalidate()
            confirmTimer = nil
        } else {
            scheduleConfirmTimerIfNotHovering()
        }
    }

    // MARK: - Actions

    @objc private func prevDeviceClicked() {
        cycleDevice(delta: -1)
    }

    @objc private func nextDeviceClicked() {
        cycleDevice(delta: 1)
    }

    @objc private func dismissClicked() {
        hide()
    }

    @objc private func sendClicked() {
        confirmSend()
    }

    @objc private func cancelProgressClicked() {
        if case .progress(let progress) = state {
            onCancelTransfer?(progress.transferID)
        }
    }

    private func confirmSend() {
        guard case .confirm(let item, _) = state, let selection = currentSelection else { return }
        lastTargetDeviceName = selection.targetKey
        onRememberTargetName?(selection.targetKey)
        unregisterHotKeys()
        confirmTimer?.invalidate()
        confirmTimer = nil
        state = .hidden
        panel.orderOut(nil)
        onConfirmSend?(item, selection)
    }

    // MARK: - Carbon Global Hotkeys (Registered ONLY while Confirm is visible)

    private func registerHotKeys() {
        unregisterHotKeys()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.hotKeyEventCallback,
            1,
            &eventSpec,
            userData,
            &hotKeyHandlerRef
        )
        guard installStatus == noErr else {
            hotKeyHandlerRef = nil
            return
        }

        let modifiers = UInt32(controlKey | shiftKey)
        let mappings: [(id: UInt32, keyCode: Int)] = [
            (1, kVK_Return),
            (2, kVK_LeftArrow),
            (3, kVK_RightArrow)
        ]

        for mapping in mappings {
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: mapping.id)
            let status = RegisterEventHotKey(
                UInt32(mapping.keyCode),
                modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
            }
        }
    }

    private func unregisterHotKeys() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = hotKeyHandlerRef {
            RemoveEventHandler(handler)
            hotKeyHandlerRef = nil
        }
    }

    private static let hotKeyEventCallback: EventHandlerUPP = { _, eventRef, userData in
        guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            eventRef,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        guard status == noErr, hotKeyID.signature == TransferHUDPanel.hotKeySignature else {
            return OSStatus(eventNotHandledErr)
        }

        let hud = Unmanaged<TransferHUDPanel>.fromOpaque(userData).takeUnretainedValue()
        let actionID = hotKeyID.id
        DispatchQueue.main.async {
            guard case .confirm = hud.state else { return }
            switch actionID {
            case 1:
                hud.confirmSend()
            case 2:
                hud.cycleDevice(delta: -1)
            case 3:
                hud.cycleDevice(delta: 1)
            default:
                break
            }
        }
        return noErr
    }
}
