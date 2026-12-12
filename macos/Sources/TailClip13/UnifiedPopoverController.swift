import AppKit
import Foundation
import QuartzCore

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

enum HUDTargetSelection: Sendable, Equatable {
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

enum PopoverState {
    case hidden
    case confirm(item: HUDConfirmItem, clients: [ConnectedClientInfo])
    case progress(TransferProgress)
    case toast(TransferOutcome)
    case pairingQR(uri: String)
}

private final class HoverTrackingContainerView: NSView {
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

final class UnifiedPopoverController: NSObject, NSPopoverDelegate {
    static let headroomBytes: UInt64 = 52_428_800 // 50 MB
    static let confirmTimeoutSeconds: TimeInterval = 6.0
    static let toastTimeoutSeconds: TimeInterval = 2.5
    static let progressThrottleSeconds: TimeInterval = 0.1
    static let popoverWidth: CGFloat = 368
    static let qrPopoverWidth: CGFloat = 312
    static let qrFooterString = "Both devices must be on the same Tailscale network"

    private let popover = NSPopover()
    private let viewController = NSViewController()
    private let containerView = HoverTrackingContainerView()
    private let contentStack = NSStackView()
    private var contentWidthConstraint: NSLayoutConstraint?

    private(set) var state: PopoverState = .hidden
    private(set) var targetOptions: [HUDTargetSelection] = []
    private(set) var selectedTargetIndex: Int = 0
    private(set) var lastTargetDeviceName: String?

    private(set) var isHovering: Bool = false
    private(set) var isPopUpMenuOpen: Bool = false
    private(set) var isStatusMenuOpen: Bool = false

    private var confirmTimer: Timer?
    private(set) var confirmRemaining: TimeInterval = UnifiedPopoverController.confirmTimeoutSeconds
    private var confirmLastTick: Date?

    private var toastTimer: Timer?

    private var lastProgressRenderDate: Date = .distantPast
    private var lastRenderedProgressID: UUID?
    private var pendingProgress: TransferProgress?
    private var progressThrottleWorkItem: DispatchWorkItem?
    private var preparingTransferID: UUID?
    private var isProgrammaticClose = false
    private var stateGeneration: UInt64 = 0

    // Confirm UI elements
    private let confirmThumbnailView = NSImageView()
    private let confirmTitleLabel = NSTextField(labelWithString: "")
    private let confirmSubtitleLabel = NSTextField(labelWithString: "")
    private let toLabel = NSTextField(labelWithString: "To:")
    private let targetPopUpButton = NSPopUpButton(frame: .zero, pullsDown: false)
    private let spaceWarningLabel = NSTextField(labelWithString: "")
    private let dismissButton = NSButton(title: "Dismiss", target: nil, action: nil)
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)

    // Progress UI elements
    private let progressHeaderLabel = NSTextField(labelWithString: "")
    private let progressDetailLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let progressMetricsLabel = NSTextField(labelWithString: "")
    private let cancelProgressButton = NSButton(title: "Cancel", target: nil, action: nil)

    // Toast UI elements
    private let toastIconView = NSImageView()
    private let toastTitleLabel = NSTextField(labelWithString: "")
    private let toastMessageLabel = NSTextField(labelWithString: "")

    // Pairing QR UI elements
    private let qrTitleLabel = NSTextField(labelWithString: "Scan with TailClip13 Android")
    private let qrImageView = NSImageView()
    private let qrURILabel = NSTextField(wrappingLabelWithString: "")
    private let qrCopyButton = NSButton(title: "Copy Pairing URI", target: nil, action: nil)
    private let qrRotateButton = NSButton(title: "Rotate Token", target: nil, action: nil)
    private let qrFooterLabel = NSTextField(wrappingLabelWithString: UnifiedPopoverController.qrFooterString)

    // Callbacks
    var anchorButtonProvider: (() -> NSStatusBarButton?)?
    var pairingURIProvider: (() -> String)?
    var onRotateToken: (() -> String)?
    var onConfirmSend: ((HUDConfirmItem, HUDTargetSelection) -> Void)?
    var onCancelTransfer: ((UUID) -> Void)?
    var onRememberTargetName: ((String) -> Void)?

    init(
        lastTargetDeviceName: String? = nil,
        anchorButtonProvider: (() -> NSStatusBarButton?)? = nil,
        pairingURIProvider: (() -> String)? = nil
    ) {
        self.lastTargetDeviceName = lastTargetDeviceName
        self.anchorButtonProvider = anchorButtonProvider
        self.pairingURIProvider = pairingURIProvider

        super.init()
        configurePopover()
        configureSubviews()
        registerPopUpObservers()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        confirmTimer?.invalidate()
        toastTimer?.invalidate()
        progressThrottleWorkItem?.cancel()
    }

    // MARK: - Public / Internal API

    var popoverBehavior: NSPopover.Behavior {
        popover.behavior
    }

    var isShown: Bool {
        popover.isShown
    }

    var isConfirmTimerScheduled: Bool {
        confirmTimer != nil
    }

    var targetOptionTitles: [String] {
        targetPopUpButton.itemTitles
    }

    var popUpButtonItemCount: Int {
        targetPopUpButton.numberOfItems
    }

    var containerAlphaValue: CGFloat {
        containerView.alphaValue
    }

    var contentStackAlphaValue: CGFloat {
        contentStack.alphaValue
    }

    var currentSelection: HUDTargetSelection? {
        guard !targetOptions.isEmpty else { return nil }
        let idx = max(0, min(selectedTargetIndex, targetOptions.count - 1))
        return targetOptions[idx]
    }

    var spaceWarningText: String {
        spaceWarningLabel.stringValue
    }

    var spaceWarningColor: NSColor? {
        spaceWarningLabel.textColor
    }

    var qrFooterText: String {
        qrFooterLabel.stringValue
    }

    var qrURIText: String {
        qrURILabel.stringValue
    }

    func updateLastTargetDeviceName(_ name: String?) {
        lastTargetDeviceName = name
    }

    func showConfirm(item: HUDConfirmItem, clients: [ConnectedClientInfo]) {
        guard !clients.isEmpty else { return }
        if case .progress = state {
            return
        }

        stateGeneration &+= 1
        toastTimer?.invalidate()
        toastTimer = nil
        progressThrottleWorkItem?.cancel()
        progressThrottleWorkItem = nil
        pendingProgress = nil
        preparingTransferID = nil
        isPopUpMenuOpen = false
        if !popover.isShown {
            isHovering = false
        }

        popover.behavior = .applicationDefined
        state = .confirm(item: item, clients: clients)
        rebuildTargetOptions(clients: clients, preferredName: lastTargetDeviceName)
        renderConfirm(item: item)
        resetConfirmAutoDismiss()
        layoutAndShowPopover(width: Self.popoverWidth)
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
        resetConfirmAutoDismiss()
        layoutAndShowPopover(width: Self.popoverWidth)
    }

    func showProgress(_ progress: TransferProgress) {
        stateGeneration &+= 1
        confirmTimer?.invalidate()
        confirmTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil
        preparingTransferID = nil
        isPopUpMenuOpen = false

        popover.behavior = .applicationDefined
        state = .progress(progress)
        pendingProgress = progress

        let now = Date()
        let isNewTransfer = progress.transferID != lastRenderedProgressID
        let isComplete = progress.totalBytes > 0 && progress.bytesTransferred >= progress.totalBytes
        let elapsed = now.timeIntervalSince(lastProgressRenderDate)

        if isNewTransfer || isComplete || elapsed >= Self.progressThrottleSeconds {
            progressThrottleWorkItem?.cancel()
            progressThrottleWorkItem = nil
            renderProgressNow(progress, isIndeterminatePreparing: false)
        } else if progressThrottleWorkItem == nil {
            let delay = max(0.01, Self.progressThrottleSeconds - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.progressThrottleWorkItem = nil
                if case .progress = self.state, let latest = self.pendingProgress {
                    self.renderProgressNow(latest, isIndeterminatePreparing: false)
                }
            }
            progressThrottleWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func showOutcome(_ outcome: TransferOutcome) {
        stateGeneration &+= 1
        confirmTimer?.invalidate()
        confirmTimer = nil
        progressThrottleWorkItem?.cancel()
        progressThrottleWorkItem = nil
        pendingProgress = nil
        lastRenderedProgressID = nil
        preparingTransferID = nil
        isPopUpMenuOpen = false

        popover.behavior = .applicationDefined
        state = .toast(outcome)
        renderToast(outcome)
        layoutAndShowPopover(width: Self.popoverWidth)

        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: Self.toastTimeoutSeconds, repeats: false) { [weak self] _ in
            self?.fadeOutAndHide()
        }
    }

    func showPairingQR() {
        if case .progress = state {
            return
        }
        if case .pairingQR = state {
            hide()
            return
        }

        stateGeneration &+= 1
        confirmTimer?.invalidate()
        confirmTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil
        progressThrottleWorkItem?.cancel()
        progressThrottleWorkItem = nil
        pendingProgress = nil
        preparingTransferID = nil
        isPopUpMenuOpen = false

        let uri = pairingURIProvider?() ?? ""
        popover.behavior = .transient
        state = .pairingQR(uri: uri)
        renderPairingQR(uri: uri)
        layoutAndShowPopover(width: Self.qrPopoverWidth, activateForPairingQR: true)
    }

    func hide() {
        stateGeneration &+= 1
        confirmTimer?.invalidate()
        confirmTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil
        progressThrottleWorkItem?.cancel()
        progressThrottleWorkItem = nil
        pendingProgress = nil
        lastRenderedProgressID = nil
        preparingTransferID = nil
        isHovering = false
        isPopUpMenuOpen = false
        state = .hidden
        containerView.layer?.removeAllAnimations()
        contentStack.layer?.removeAllAnimations()
        contentStack.alphaValue = 1.0
        containerView.alphaValue = 1.0

        closePopoverIfShown()
    }

    // MARK: - Menu Bar Dropdown Coordination

    func handleMenuWillOpen() {
        isStatusMenuOpen = true
        if case .pairingQR = state {
            hide()
            return
        }
        if case .confirm = state {
            pauseConfirmTimer()
        }
    }

    func handleMenuDidClose() {
        isStatusMenuOpen = false
        if case .confirm = state {
            resumeConfirmTimerIfEligible()
        }
    }

    // MARK: - Test & Interaction Helpers

    func selectTarget(at index: Int) {
        guard case .confirm(let item, _) = state,
              index >= 0, index < targetOptions.count else {
            return
        }
        selectedTargetIndex = index
        if targetPopUpButton.numberOfItems > index {
            targetPopUpButton.selectItem(at: index)
        }
        updateSelectedTargetLabels(itemSize: item.size)
        resetConfirmAutoDismiss()
    }

    func triggerSend() {
        confirmSend()
    }

    func triggerDismiss() {
        hide()
    }

    func triggerCancelProgress() {
        cancelProgressClicked()
    }

    func simulateHoverChanged(_ hovering: Bool) {
        handleHoverChanged(hovering)
    }

    func simulatePopUpMenuOpenChanged(_ open: Bool) {
        handlePopUpMenuOpenChanged(open)
    }

    func triggerToastFadeOut() {
        fadeOutAndHide()
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        if isProgrammaticClose {
            return
        }
        if case .pairingQR = state {
            stateGeneration &+= 1
            confirmTimer?.invalidate()
            confirmTimer = nil
            toastTimer?.invalidate()
            toastTimer = nil
            isHovering = false
            state = .hidden
        }
    }

    // MARK: - Configuration

    private func configurePopover() {
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self

        containerView.wantsLayer = true
        containerView.onHoverChanged = { [weak self] hovering in
            self?.handleHoverChanged(hovering)
        }

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 14
        contentStack.wantsLayer = true
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        containerView.addSubview(contentStack)
        let widthConstraint = contentStack.widthAnchor.constraint(equalToConstant: Self.popoverWidth - 40)
        self.contentWidthConstraint = widthConstraint

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 20),
            contentStack.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -20),
            contentStack.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -20),
            widthConstraint
        ])

        viewController.view = containerView
        popover.contentViewController = viewController
    }

    private func configureSubviews() {
        confirmThumbnailView.imageScaling = .scaleProportionallyUpOrDown
        confirmThumbnailView.wantsLayer = true
        confirmThumbnailView.layer?.cornerRadius = 10
        confirmThumbnailView.layer?.masksToBounds = true
        confirmThumbnailView.layer?.borderWidth = 0.5
        confirmThumbnailView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        confirmThumbnailView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            confirmThumbnailView.widthAnchor.constraint(equalToConstant: 52),
            confirmThumbnailView.heightAnchor.constraint(equalToConstant: 52)
        ])

        confirmTitleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        confirmTitleLabel.lineBreakMode = .byTruncatingMiddle
        confirmTitleLabel.maximumNumberOfLines = 1

        confirmSubtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        confirmSubtitleLabel.textColor = .secondaryLabelColor
        confirmSubtitleLabel.lineBreakMode = .byTruncatingTail
        confirmSubtitleLabel.maximumNumberOfLines = 1

        toLabel.font = .systemFont(ofSize: 13, weight: .medium)
        toLabel.textColor = .secondaryLabelColor
        toLabel.setContentHuggingPriority(.required, for: .horizontal)
        toLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        targetPopUpButton.controlSize = .regular
        targetPopUpButton.target = self
        targetPopUpButton.action = #selector(targetPopUpChanged)
        targetPopUpButton.setContentHuggingPriority(.defaultLow, for: .horizontal)

        spaceWarningLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        spaceWarningLabel.lineBreakMode = .byTruncatingTail
        spaceWarningLabel.maximumNumberOfLines = 2

        dismissButton.bezelStyle = .rounded
        dismissButton.controlSize = .regular
        dismissButton.target = self
        dismissButton.action = #selector(dismissClicked)

        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .regular
        sendButton.bezelColor = .controlAccentColor
        sendButton.keyEquivalent = "\r"
        sendButton.target = self
        sendButton.action = #selector(sendClicked)

        progressHeaderLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        progressDetailLabel.font = .systemFont(ofSize: 12, weight: .regular)
        progressDetailLabel.textColor = .secondaryLabelColor
        progressDetailLabel.lineBreakMode = .byTruncatingMiddle
        progressDetailLabel.maximumNumberOfLines = 1

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        progressMetricsLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        progressMetricsLabel.textColor = .secondaryLabelColor

        cancelProgressButton.bezelStyle = .rounded
        cancelProgressButton.controlSize = .small
        cancelProgressButton.target = self
        cancelProgressButton.action = #selector(cancelProgressClicked)

        toastIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toastIconView.widthAnchor.constraint(equalToConstant: 26),
            toastIconView.heightAnchor.constraint(equalToConstant: 26)
        ])

        toastTitleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        toastTitleLabel.lineBreakMode = .byTruncatingMiddle
        toastTitleLabel.maximumNumberOfLines = 1

        toastMessageLabel.font = .systemFont(ofSize: 12, weight: .regular)
        toastMessageLabel.textColor = .secondaryLabelColor
        toastMessageLabel.lineBreakMode = .byTruncatingTail
        toastMessageLabel.maximumNumberOfLines = 2

        qrTitleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        qrTitleLabel.alignment = .center

        qrImageView.imageScaling = .scaleProportionallyUpOrDown
        qrImageView.wantsLayer = true
        qrImageView.layer?.cornerRadius = 8
        qrImageView.layer?.masksToBounds = true
        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            qrImageView.widthAnchor.constraint(equalToConstant: 210),
            qrImageView.heightAnchor.constraint(equalToConstant: 210)
        ])

        qrURILabel.font = .monospacedSystemFont(ofSize: 9.5, weight: .regular)
        qrURILabel.textColor = .secondaryLabelColor
        qrURILabel.isSelectable = true
        qrURILabel.maximumNumberOfLines = 3
        qrURILabel.preferredMaxLayoutWidth = Self.qrPopoverWidth - 40

        qrCopyButton.bezelStyle = .rounded
        qrCopyButton.controlSize = .regular
        qrCopyButton.target = self
        qrCopyButton.action = #selector(copyPairingURIClicked)

        qrRotateButton.bezelStyle = .rounded
        qrRotateButton.controlSize = .regular
        qrRotateButton.target = self
        qrRotateButton.action = #selector(rotateTokenClicked)

        qrFooterLabel.font = .systemFont(ofSize: 11, weight: .regular)
        qrFooterLabel.textColor = .secondaryLabelColor
        qrFooterLabel.alignment = .center
        qrFooterLabel.maximumNumberOfLines = 2
        qrFooterLabel.preferredMaxLayoutWidth = Self.qrPopoverWidth - 40
    }

    private func registerPopUpObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(popUpButtonWillPopUp(_:)),
            name: NSPopUpButton.willPopUpNotification,
            object: targetPopUpButton
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuDidEndTracking(_:)),
            name: NSMenu.didEndTrackingNotification,
            object: nil
        )
    }

    // MARK: - Rendering

    private func clearStack() {
        for view in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func resetViewAlphaAndAnimations() {
        containerView.layer?.removeAllAnimations()
        contentStack.layer?.removeAllAnimations()
        containerView.alphaValue = 1.0
        contentStack.alphaValue = 1.0
    }

    private func renderConfirm(item: HUDConfirmItem) {
        clearStack()
        resetViewAlphaAndAnimations()
        contentStack.alignment = .leading
        contentStack.spacing = 14
        contentWidthConstraint?.constant = Self.popoverWidth - 40

        // Preview header row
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
        titleCol.spacing = 3

        let headerRow = NSStackView(views: [confirmThumbnailView, titleCol])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 12
        contentStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        // Destination "To:" row with full-width NSPopUpButton
        let toRow = NSStackView(views: [toLabel, targetPopUpButton])
        toRow.orientation = .horizontal
        toRow.alignment = .centerY
        toRow.spacing = 10
        contentStack.addArrangedSubview(toRow)
        toRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        // Free-space readout / low-space warning
        updateSelectedTargetLabels(itemSize: item.size)
        contentStack.addArrangedSubview(spaceWarningLabel)
        spaceWarningLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        // Action row: right-aligned Dismiss + prominent Send
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actionsRow = NSStackView(views: [spacer, dismissButton, sendButton])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 10
        contentStack.addArrangedSubview(actionsRow)
        actionsRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }

    private func updateSelectedTargetLabels(itemSize: UInt64) {
        guard let selection = currentSelection else { return }
        let required = itemSize &+ Self.headroomBytes

        switch selection {
        case .all(let clients):
            let lowClients = clients.filter { client in
                if let free = client.freeBytes {
                    return free < required
                }
                return false
            }
            if !lowClients.isEmpty {
                let names = lowClients.map(\.name).joined(separator: ", ")
                let minFree = lowClients.compactMap(\.freeBytes).min() ?? 0
                let freeText = ByteCountFormatter.string(fromByteCount: Int64(minFree), countStyle: .file)
                spaceWarningLabel.stringValue = "⚠ Low space on \(names) (\(freeText) free)"
                spaceWarningLabel.textColor = .systemOrange
            } else {
                spaceWarningLabel.stringValue = "Send to all \(clients.count) connected devices"
                spaceWarningLabel.textColor = .secondaryLabelColor
            }

        case .single(let client):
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

    private func renderProgressNow(_ progress: TransferProgress, isIndeterminatePreparing: Bool) {
        if !isIndeterminatePreparing {
            lastProgressRenderDate = Date()
            lastRenderedProgressID = progress.transferID
        }

        clearStack()
        resetViewAlphaAndAnimations()
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentWidthConstraint?.constant = Self.popoverWidth - 40

        let arrow = progress.direction == .upload ? "↑ Sending" : "↓ Receiving"
        progressHeaderLabel.stringValue = arrow
        progressDetailLabel.stringValue = "\(progress.filename) • \(progress.deviceName)"

        if isIndeterminatePreparing {
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            progressMetricsLabel.stringValue = "Preparing transfer…"
        } else {
            progressBar.stopAnimation(nil)
            progressBar.isIndeterminate = false
            let total = max(progress.totalBytes, 1)
            let clampedBytes = min(progress.bytesTransferred, total)
            let fraction = Double(clampedBytes) / Double(total)
            let pct = Int((fraction * 100.0).rounded())
            progressBar.doubleValue = fraction * 100.0

            let sentMB = Double(clampedBytes) / 1_048_576.0
            let totalMB = Double(progress.totalBytes) / 1_048_576.0
            progressMetricsLabel.stringValue = String(format: "%d%%  •  %.1f / %.1f MB", pct, sentMB, totalMB)
        }

        contentStack.addArrangedSubview(progressHeaderLabel)
        contentStack.addArrangedSubview(progressDetailLabel)
        contentStack.addArrangedSubview(progressBar)
        progressBar.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerRow = NSStackView(views: [progressMetricsLabel, spacer, cancelProgressButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 10
        contentStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        layoutAndShowPopover(width: Self.popoverWidth)
    }

    private func renderToast(_ outcome: TransferOutcome) {
        clearStack()
        resetViewAlphaAndAnimations()
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentWidthConstraint?.constant = Self.popoverWidth - 40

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
        textCol.spacing = 3

        let row = NSStackView(views: [toastIconView, textCol])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        contentStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }

    private func renderPairingQR(uri: String) {
        clearStack()
        resetViewAlphaAndAnimations()
        contentStack.alignment = .centerX
        contentStack.spacing = 10
        contentWidthConstraint?.constant = Self.qrPopoverWidth - 40

        qrImageView.image = QRGenerator.nsImage(for: uri, scale: 8)
        qrURILabel.stringValue = uri
        qrFooterLabel.stringValue = Self.qrFooterString

        let buttonRow = NSStackView(views: [qrCopyButton, qrRotateButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        contentStack.addArrangedSubview(qrTitleLabel)
        contentStack.addArrangedSubview(qrImageView)
        contentStack.addArrangedSubview(qrURILabel)
        contentStack.addArrangedSubview(buttonRow)
        contentStack.addArrangedSubview(qrFooterLabel)
    }

    private func layoutAndShowPopover(width: CGFloat, activateForPairingQR: Bool = false) {
        containerView.layoutSubtreeIfNeeded()
        let fittingSize = containerView.fittingSize
        let height = max(72, fittingSize.height)
        popover.contentSize = NSSize(width: width, height: height)

        guard let button = anchorButtonProvider?(), button.window != nil else {
            return
        }

        if activateForPairingQR {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }

        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func closePopoverIfShown() {
        if popover.isShown {
            isProgrammaticClose = true
            popover.performClose(nil)
            isProgrammaticClose = false
        }
    }

    private func fadeOutAndHide() {
        let gen = stateGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            containerView.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.stateGeneration == gen else { return }
                if case .toast = self.state {
                    self.hide()
                }
            }
        })
    }

    // MARK: - Target Options & Confirm Timer

    private func rebuildTargetOptions(clients: [ConnectedClientInfo], preferredName: String?) {
        targetPopUpButton.removeAllItems()

        if clients.count > 1 {
            targetOptions = [.all(clients: clients)] + clients.map { .single(client: $0) }
            targetPopUpButton.menu?.addItem(NSMenuItem(title: "All Devices (\(clients.count))", action: nil, keyEquivalent: ""))
            for client in clients {
                targetPopUpButton.menu?.addItem(NSMenuItem(title: client.name, action: nil, keyEquivalent: ""))
            }
        } else if let only = clients.first {
            targetOptions = [.single(client: only)]
            targetPopUpButton.menu?.addItem(NSMenuItem(title: only.name, action: nil, keyEquivalent: ""))
        } else {
            targetOptions = []
        }

        if let preferredName,
           let idx = targetOptions.firstIndex(where: { $0.targetKey == preferredName }) {
            selectedTargetIndex = idx
        } else {
            selectedTargetIndex = 0
        }

        if !targetOptions.isEmpty, targetPopUpButton.numberOfItems > selectedTargetIndex {
            targetPopUpButton.selectItem(at: selectedTargetIndex)
        }
    }

    private func resetConfirmAutoDismiss() {
        confirmRemaining = Self.confirmTimeoutSeconds
        confirmLastTick = Date()
        scheduleConfirmTimerIfEligible()
    }

    private func scheduleConfirmTimerIfEligible() {
        confirmTimer?.invalidate()
        confirmTimer = nil
        guard !isHovering, !isPopUpMenuOpen, !isStatusMenuOpen, case .confirm = state else {
            return
        }
        confirmLastTick = Date()
        confirmTimer = Timer.scheduledTimer(withTimeInterval: confirmRemaining, repeats: false) { [weak self] _ in
            guard let self else { return }
            if case .confirm = self.state {
                self.hide()
            }
        }
    }

    private func pauseConfirmTimer() {
        guard case .confirm = state else { return }
        if confirmTimer != nil, let last = confirmLastTick {
            confirmRemaining = max(1.0, confirmRemaining - Date().timeIntervalSince(last))
        }
        confirmTimer?.invalidate()
        confirmTimer = nil
        confirmLastTick = nil
    }

    private func resumeConfirmTimerIfEligible() {
        guard case .confirm = state else { return }
        scheduleConfirmTimerIfEligible()
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovering = hovering
        guard case .confirm = state else { return }
        if hovering {
            pauseConfirmTimer()
        } else {
            resumeConfirmTimerIfEligible()
        }
    }

    private func handlePopUpMenuOpenChanged(_ open: Bool) {
        isPopUpMenuOpen = open
        guard case .confirm = state else { return }
        if open {
            pauseConfirmTimer()
        } else {
            resumeConfirmTimerIfEligible()
        }
    }

    @objc private func popUpButtonWillPopUp(_ notification: Notification) {
        handlePopUpMenuOpenChanged(true)
    }

    @objc private func menuDidEndTracking(_ notification: Notification) {
        guard let trackedMenu = notification.object as? NSMenu,
              trackedMenu === targetPopUpButton.menu else {
            return
        }
        handlePopUpMenuOpenChanged(false)
    }

    // MARK: - Actions

    @objc private func targetPopUpChanged() {
        guard case .confirm(let item, _) = state, !targetOptions.isEmpty else { return }
        let idx = targetPopUpButton.indexOfSelectedItem
        guard idx >= 0, idx < targetOptions.count else { return }
        selectedTargetIndex = idx
        updateSelectedTargetLabels(itemSize: item.size)
        resetConfirmAutoDismiss()
    }

    @objc private func dismissClicked() {
        hide()
    }

    @objc private func sendClicked() {
        confirmSend()
    }

    @objc private func cancelProgressClicked() {
        if case .progress(let progress) = state {
            if progress.transferID == preparingTransferID {
                hide()
            } else {
                onCancelTransfer?(progress.transferID)
            }
        }
    }

    @objc private func copyPairingURIClicked() {
        let uri = pairingURIProvider?() ?? ""
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(uri, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    @objc private func rotateTokenClicked() {
        guard let newURI = onRotateToken?() else { return }
        if case .pairingQR = state {
            state = .pairingQR(uri: newURI)
        }
        qrImageView.image = QRGenerator.nsImage(for: newURI, scale: 8)
        qrURILabel.stringValue = newURI
        layoutAndShowPopover(width: Self.qrPopoverWidth)
    }

    private func confirmSend() {
        guard case .confirm(let item, _) = state, let selection = currentSelection else { return }
        lastTargetDeviceName = selection.targetKey
        onRememberTargetName?(selection.targetKey)

        confirmTimer?.invalidate()
        confirmTimer = nil
        isPopUpMenuOpen = false

        let targetLabel: String
        switch selection {
        case .all(let clients):
            targetLabel = "All (\(clients.count))"
        case .single(let client):
            targetLabel = client.name
        }

        stateGeneration &+= 1
        let gen = stateGeneration
        let prepID = UUID()
        preparingTransferID = prepID
        let placeholderProgress = TransferProgress(
            transferID: prepID,
            direction: .upload,
            filename: item.filename,
            deviceName: targetLabel,
            bytesTransferred: 0,
            totalBytes: item.size
        )
        state = .progress(placeholderProgress)
        popover.behavior = .applicationDefined

        // Native macOS transition from Confirm into Sending inside the same open NSPopover
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            contentStack.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.stateGeneration == gen else { return }
                if case .progress(let active) = self.state, active.transferID == prepID {
                    self.renderProgressNow(active, isIndeterminatePreparing: true)
                }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    self.contentStack.animator().alphaValue = 1.0
                }
            }
        })

        onConfirmSend?(item, selection)
    }
}
