import AppKit
import Foundation
import Testing
@testable import TailClip

@Suite
struct UnifiedPopoverTests {
    @MainActor
    @Test
    func confirmTargetsRememberedSelectionAndLowSpaceHeadroom() {
        let pixel = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 120_000_000)
        let galaxy = ConnectedClientInfo(id: UUID(), name: "Galaxy S25", freeBytes: 40_000_000)

        let controller = UnifiedPopoverController(lastTargetDeviceName: "Galaxy S25")
        let item = HUDConfirmItem(content: .image(data: Data(repeating: 0x11, count: 1024), filename: "clip.png", mime: "image/png"))

        controller.showConfirm(item: item, clients: [pixel, galaxy])

        #expect(UnifiedPopoverController.confirmTimeoutSeconds == 6.0)
        #expect(UnifiedPopoverController.toastTimeoutSeconds == 2.5)
        #expect(UnifiedPopoverController.headroomBytes == 52_428_800)
        #expect(controller.popoverBehavior == .applicationDefined)
        #expect(controller.targetOptionTitles == ["All Devices (2)", "Pixel 9", "Galaxy S25"])
        #expect(controller.selectedTargetIndex == 2)
        #expect(controller.currentSelection == .single(client: galaxy))

        // Galaxy has 40 MB < (1 KB + 50 MB headroom) -> orange low-space warning
        #expect(controller.spaceWarningText.contains("Low space on Galaxy S25"))
        #expect(controller.spaceWarningColor == .systemOrange)

        // Select Pixel 9 (120 MB >= 1 KB + 50 MB) -> normal free readout
        controller.selectTarget(at: 1)
        #expect(controller.currentSelection == .single(client: pixel))
        #expect(controller.spaceWarningText.contains("free on Pixel 9"))
        #expect(controller.spaceWarningColor == .secondaryLabelColor)

        // Select All Devices (2) -> flags Galaxy S25 as low space
        controller.selectTarget(at: 0)
        #expect(controller.currentSelection == .all(clients: [pixel, galaxy]))
        #expect(controller.spaceWarningText.contains("Low space on Galaxy S25"))
        #expect(controller.spaceWarningColor == .systemOrange)

        // Single client mode uses single client option directly
        let singleController = UnifiedPopoverController()
        singleController.showConfirm(item: item, clients: [pixel])
        #expect(singleController.targetOptionTitles == ["Pixel 9"])
        #expect(singleController.currentSelection == .single(client: pixel))
    }

    @MainActor
    @Test
    func duplicateDisplayNamesSelectByIndex() {
        let first = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 200_000_000)
        let galaxy = ConnectedClientInfo(id: UUID(), name: "Galaxy", freeBytes: 150_000_000)
        let second = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 10_000_000)

        let controller = UnifiedPopoverController()
        let item = HUDConfirmItem(content: .image(data: Data(repeating: 0x22, count: 512), filename: "a.png", mime: "image/png"))
        controller.showConfirm(item: item, clients: [first, galaxy, second])

        #expect(controller.popUpButtonItemCount == 4)
        #expect(controller.targetOptionTitles == ["All Devices (3)", "Pixel 9", "Galaxy", "Pixel 9"])

        controller.selectTarget(at: 2)
        #expect(controller.currentSelection == .single(client: galaxy))
        #expect(controller.spaceWarningColor == .secondaryLabelColor)

        controller.selectTarget(at: 3)
        #expect(controller.currentSelection == .single(client: second))
        #expect(controller.spaceWarningColor == .systemOrange)

        controller.selectTarget(at: 1)
        #expect(controller.currentSelection == .single(client: first))
        #expect(controller.spaceWarningColor == .secondaryLabelColor)
    }

    @MainActor
    @Test
    func toastFadeOutAndSendAnimationDoNotClobberSubsequentState() async throws {
        let client = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 500_000_000)
        let controller = UnifiedPopoverController()

        // 1. Trigger toast fade-out, then immediately start a new .progress transfer
        let firstOutcome = TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "old.png",
            deviceName: "Pixel 9",
            success: true,
            message: "Sent"
        )
        controller.showOutcome(firstOutcome)
        controller.triggerToastFadeOut()

        let activeTransferID = UUID()
        let activeProgress = TransferProgress(
            transferID: activeTransferID,
            direction: .upload,
            filename: "new.png",
            deviceName: "Pixel 9",
            bytesTransferred: 1024,
            totalBytes: 4096
        )
        controller.showProgress(activeProgress)

        // Wait past the 0.25s fade-out animation completion
        try await Task.sleep(nanoseconds: 350_000_000)

        if case .progress(let current) = controller.state {
            #expect(current.transferID == activeTransferID)
        } else {
            Issue.record("Stale toast fade-out clobbered active .progress state")
        }
        #expect(controller.containerAlphaValue == 1.0)
        #expect(controller.contentStackAlphaValue == 1.0)

        // 2. Trigger toast fade-out, then immediately replace with a new .toast outcome
        controller.showOutcome(firstOutcome)
        controller.triggerToastFadeOut()

        let secondOutcomeID = UUID()
        let secondOutcome = TransferOutcome(
            transferID: secondOutcomeID,
            direction: .download,
            filename: "second.png",
            deviceName: "Pixel 9",
            success: true,
            message: "Received"
        )
        controller.showOutcome(secondOutcome)

        try await Task.sleep(nanoseconds: 350_000_000)
        if case .toast(let currentOutcome) = controller.state {
            #expect(currentOutcome.transferID == secondOutcomeID)
        } else {
            Issue.record("Stale toast fade-out clobbered subsequent .toast state")
        }
        #expect(controller.containerAlphaValue == 1.0)
        #expect(controller.contentStackAlphaValue == 1.0)

        // 3. Trigger send animation, then immediately transition to .progress / .toast
        controller.hide()
        let item = HUDConfirmItem(content: .image(data: Data(repeating: 0x44, count: 1024), filename: "send.png", mime: "image/png"))
        controller.showConfirm(item: item, clients: [client])
        let quickOutcomeID = UUID()
        controller.onConfirmSend = { _, _ in
            controller.showOutcome(TransferOutcome(
                transferID: quickOutcomeID,
                direction: .upload,
                filename: "send.png",
                deviceName: "Pixel 9",
                success: false,
                message: "Cancelled"
            ))
        }
        controller.triggerSend()

        try await Task.sleep(nanoseconds: 300_000_000)
        if case .toast(let outcomeAfterSend) = controller.state {
            #expect(outcomeAfterSend.transferID == quickOutcomeID)
        } else {
            Issue.record("Send animation clobbered immediate outcome")
        }
        #expect(controller.containerAlphaValue == 1.0)
        #expect(controller.contentStackAlphaValue == 1.0)
    }

    @MainActor
    @Test
    func hideAndReshowResetsHoverStateAndSchedulesConfirmTimer() {
        let client = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 500_000_000)
        let controller = UnifiedPopoverController()
        let item = HUDConfirmItem(content: .image(data: Data(repeating: 0x55, count: 512), filename: "hover.png", mime: "image/png"))

        controller.showConfirm(item: item, clients: [client])
        controller.simulateHoverChanged(true)
        #expect(controller.isHovering)
        #expect(!controller.isConfirmTimerScheduled)

        controller.hide()
        #expect(!controller.isHovering)

        controller.showConfirm(item: item, clients: [client])
        #expect(!controller.isHovering)
        #expect(controller.isConfirmTimerScheduled)
    }

    @MainActor
    @Test
    func confirmTimerPausesOnHoverPopUpAndStatusMenu() {
        let client = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 500_000_000)
        let controller = UnifiedPopoverController()
        let item = HUDConfirmItem(content: .image(data: Data(repeating: 0x33, count: 2048), filename: "photo.jpg", mime: "image/jpeg"))

        controller.showConfirm(item: item, clients: [client])
        #expect(controller.isConfirmTimerScheduled)
        #expect(controller.confirmRemaining == 6.0)

        // Hover pauses timer
        controller.simulateHoverChanged(true)
        #expect(controller.isHovering)
        #expect(!controller.isConfirmTimerScheduled)
        #expect(controller.confirmRemaining >= 1.0)

        // PopUp menu opens while hovering; leaving hover keeps timer paused until popup closes
        controller.simulatePopUpMenuOpenChanged(true)
        controller.simulateHoverChanged(false)
        #expect(!controller.isConfirmTimerScheduled)

        controller.simulatePopUpMenuOpenChanged(false)
        #expect(controller.isConfirmTimerScheduled)

        // Status menu open pauses timer; closing status menu resumes
        controller.handleMenuWillOpen()
        #expect(!controller.isConfirmTimerScheduled)
        controller.handleMenuDidClose()
        #expect(controller.isConfirmTimerScheduled)
    }

    @MainActor
    @Test
    func stateTransitionsAndPrecedenceInvariants() {
        let client = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 500_000_000)
        let controller = UnifiedPopoverController(
            pairingURIProvider: { "tailclip://pair?host=100.64.0.1&port=9913&token=abc&name=Mac" }
        )

        var rememberedName: String?
        var sentItem: HUDConfirmItem?
        var sentSelection: HUDTargetSelection?
        var cancelledID: UUID?

        controller.onRememberTargetName = { rememberedName = $0 }
        controller.onConfirmSend = { item, selection in
            sentItem = item
            sentSelection = selection
        }
        controller.onCancelTransfer = { cancelledID = $0 }

        // 1. Show Pairing QR -> .transient + Tailscale footer, toggles closed on second call
        controller.showPairingQR()
        #expect(controller.popoverBehavior == .transient)
        #expect(controller.qrFooterText == "Both devices must be on the same Tailscale network")
        if case .pairingQR(let uri) = controller.state {
            #expect(uri.hasPrefix("tailclip://pair?"))
        } else {
            Issue.record("Expected .pairingQR state")
        }

        controller.showPairingQR()
        if case .hidden = controller.state {} else {
            Issue.record("Expected second showPairingQR to toggle closed to .hidden")
        }

        // 2. .pairingQR is preempted cleanly by .confirm
        controller.showPairingQR()
        let item = HUDConfirmItem(content: .image(data: Data(repeating: 0x44, count: 4096), filename: "shot.png", mime: "image/png"))
        controller.showConfirm(item: item, clients: [client])
        #expect(controller.popoverBehavior == .applicationDefined)
        if case .confirm(let activeItem, _) = controller.state {
            #expect(activeItem.filename == "shot.png")
        } else {
            Issue.record("Expected .confirm to preempt .pairingQR")
        }

        // 3. Send transitions into .progress and invokes callbacks
        controller.triggerSend()
        #expect(rememberedName == "Pixel 9")
        #expect(sentItem?.filename == "shot.png")
        #expect(sentSelection == .single(client: client))
        #expect(controller.popoverBehavior == .applicationDefined)
        if case .progress = controller.state {} else {
            Issue.record("Expected .progress immediately after triggerSend")
        }

        // 4. Real progress updates; .progress cannot be interrupted by showPairingQR or showConfirm
        let transferID = UUID()
        let progress = TransferProgress(
            transferID: transferID,
            direction: .upload,
            filename: "shot.png",
            deviceName: "Pixel 9",
            bytesTransferred: 2048,
            totalBytes: 4096
        )
        controller.showProgress(progress)
        controller.showPairingQR()
        controller.showConfirm(item: item, clients: [client])
        if case .progress(let current) = controller.state {
            #expect(current.transferID == transferID)
        } else {
            Issue.record("Expected .progress to remain uninterrupted")
        }

        controller.triggerCancelProgress()
        #expect(cancelledID == transferID)

        // 5. Outcome -> .toast (.applicationDefined), then hide -> .hidden
        let outcome = TransferOutcome(
            transferID: transferID,
            direction: .upload,
            filename: "shot.png",
            deviceName: "Pixel 9",
            success: true,
            message: "Sent"
        )
        controller.showOutcome(outcome)
        #expect(controller.popoverBehavior == .applicationDefined)
        if case .toast(let activeOutcome) = controller.state {
            #expect(activeOutcome.success)
        } else {
            Issue.record("Expected .toast state")
        }

        // 6. Pairing QR can open from .toast, and menuWillOpen closes .pairingQR
        controller.showPairingQR()
        #expect(controller.popoverBehavior == .transient)
        controller.handleMenuWillOpen()
        if case .hidden = controller.state {} else {
            Issue.record("Expected handleMenuWillOpen to close .pairingQR")
        }

        // 7. Disconnecting all clients during confirm closes popover
        controller.showConfirm(item: item, clients: [client])
        controller.updateConnectedClients([])
        if case .hidden = controller.state {} else {
            Issue.record("Expected empty client list during confirm to hide popover")
        }
    }

    @MainActor
    @Test
    func menuBarTailscaleNoticeAndMenuDelegateCallbacks() {
        _ = NSApplication.shared
        let tempDownloads = FileManager.default.temporaryDirectory
        let menuBar = MenuBarController(
            bindAddress: nil,
            port: 9913,
            isPaused: false,
            clients: [],
            downloadsURL: tempDownloads
        )

        #expect(menuBar.statusMenuItemTitle == "Tailscale required — connect this Mac to Tailscale")

        menuBar.updateState(bindAddress: nil, port: 9913, isPaused: true, clients: [])
        #expect(menuBar.statusMenuItemTitle?.contains("Tailscale required — connect this Mac to Tailscale") == true)
        #expect(menuBar.statusMenuItemTitle?.contains("Paused") == true)

        menuBar.updateState(bindAddress: "100.64.0.10", port: 9913, isPaused: false, clients: [])
        #expect(menuBar.statusMenuItemTitle == "Listening on 100.64.0.10:9913")

        var qrTriggered = false
        var menuOpened = false
        var menuClosed = false
        menuBar.onShowPairingQR = { qrTriggered = true }
        menuBar.onMenuWillOpen = { menuOpened = true }
        menuBar.onMenuDidClose = { menuClosed = true }

        menuBar.triggerShowPairingQR()
        #expect(qrTriggered)

        let dummyMenu = NSMenu()
        menuBar.menuWillOpen(dummyMenu)
        menuBar.menuDidClose(dummyMenu)
        #expect(menuOpened)
        #expect(menuClosed)
    }

    @MainActor
    @Test
    func menuBarPauseTailClipAndBrowseDisabledWhenPaused() throws {
        _ = NSApplication.shared
        let tempDownloads = FileManager.default.temporaryDirectory
        let deviceID = UUID()
        let client = ConnectedClientInfo(
            id: deviceID,
            name: "Pixel 9",
            capabilities: ["fs-explorer"],
            fsServer: RemoteFSServerInfo(
                host: "100.64.0.20",
                port: 2049,
                shares: [RemoteShareInfo(id: "internal", name: "Internal Storage", mode: .rw)]
            )
        )
        let plugin = PluginStatusSummary(
            id: "file-explorer",
            name: "File Explorer",
            installedVersion: "0.1.0",
            enabled: true,
            running: true,
            channel: .dev,
            capabilities: ["fs-explorer"]
        )

        let menuBar = MenuBarController(
            bindAddress: "100.64.0.10",
            port: 9913,
            isPaused: false,
            clients: [client],
            downloadsURL: tempDownloads
        )
        menuBar.updatePlugins([plugin], mounts: [], channel: .dev)

        #expect(menuBar.menuItemTitles.contains("Pause TailClip"))
        #expect(!menuBar.menuItemTitles.contains("Resume TailClip"))
        #expect(!menuBar.menuItemTitles.contains("Pause Sync"))

        let activeBrowse = try #require(menuBar.menuItems.first { $0.title.contains("Browse in Finder") })
        #expect(activeBrowse.title == "      Browse in Finder")
        #expect(activeBrowse.isEnabled == true)
        #expect(activeBrowse.action != nil)

        menuBar.updateState(bindAddress: "100.64.0.10", port: 9913, isPaused: true, clients: [client])

        #expect(menuBar.menuItemTitles.contains("Resume TailClip"))
        #expect(!menuBar.menuItemTitles.contains("Pause TailClip"))
        #expect(!menuBar.menuItemTitles.contains("Resume Sync"))

        let pausedBrowse = try #require(menuBar.menuItems.first { $0.title.contains("Browse in Finder") })
        #expect(pausedBrowse.title == "      Browse in Finder (Paused)")
        #expect(pausedBrowse.isEnabled == false)
        #expect(pausedBrowse.action == nil)

        menuBar.updateState(bindAddress: "100.64.0.10", port: 9913, isPaused: false, clients: [client])

        #expect(menuBar.menuItemTitles.contains("Pause TailClip"))
        let resumedBrowse = try #require(menuBar.menuItems.first { $0.title.contains("Browse in Finder") })
        #expect(resumedBrowse.title == "      Browse in Finder")
        #expect(resumedBrowse.isEnabled == true)
        #expect(resumedBrowse.action != nil)
    }

    @MainActor
    @Test
    func multiFileAndTextConfirmCards() {
        let client = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 500_000_000)
        let controller = UnifiedPopoverController()
        defer { controller.hide() }

        // 1. Multi-file confirm card
        let urls = [
            URL(fileURLWithPath: "/tmp/a.png"),
            URL(fileURLWithPath: "/tmp/b.png"),
            URL(fileURLWithPath: "/tmp/c.png")
        ]
        let multiItem = HUDConfirmItem(content: .file(
            urls: urls,
            stagedData: nil,
            filename: "a.png",
            mime: "application/octet-stream",
            size: 3_072
        ))
        controller.showConfirm(item: multiItem, clients: [client])
        #expect(controller.confirmTitleText == "a.png + 2 more")
        #expect(controller.confirmSubtitleText.hasPrefix("3 files • "))

        // 2. Large multi-sentence .text confirm card -> preview + sentence count, send skips preparing animation
        let longText = "One. Two. Three. Four. Five. Six. Seven. Extra text to exercise single-line preview truncation cleanly."
        let textItem = HUDConfirmItem(content: .text(
            text: longText,
            sha256: String(repeating: "a", count: 64),
            byteCount: UInt64(longText.utf8.count),
            sentenceCount: 7
        ))
        var confirmedTextItem: HUDConfirmItem?
        controller.onConfirmSend = { item, _ in
            confirmedTextItem = item
        }
        controller.showConfirm(item: textItem, clients: [client])
        #expect(controller.confirmTitleText.hasSuffix("…"))
        #expect(controller.confirmTitleText.count == 49)
        #expect(controller.confirmSubtitleText.hasPrefix("Text • 7 sentences • "))

        controller.triggerSend()
        #expect(confirmedTextItem == textItem)
        if case .progress = controller.state {
            Issue.record("Text confirmSend should skip indeterminate preparing progress transition")
        }

        // 3. 1-sentence >= 4 KB .text confirm card -> no sentence count suffix
        let blobText = String(repeating: "x", count: 4_096)
        let blobItem = HUDConfirmItem(content: .text(
            text: blobText,
            sha256: String(repeating: "b", count: 64),
            byteCount: 4_096,
            sentenceCount: 1
        ))
        controller.showConfirm(item: blobItem, clients: [client])
        #expect(controller.confirmSubtitleText.hasPrefix("Text • "))
        #expect(!controller.confirmSubtitleText.contains("sentences"))

        // 4. Staged >= 256 KB clipboard.txt confirm card
        let stagedBytes = Data(repeating: 0x41, count: ClipboardMonitor.inlineTextLimitBytes)
        let stagedItem = HUDConfirmItem(content: .file(
            urls: [],
            stagedData: stagedBytes,
            filename: "clipboard.txt",
            mime: "text/plain; charset=utf-8",
            size: UInt64(stagedBytes.count)
        ))
        controller.showConfirm(item: stagedItem, clients: [client])
        #expect(controller.confirmTitleText == "clipboard.txt")
        #expect(controller.confirmSubtitleText.hasPrefix("Large text • "))
    }

    @MainActor
    @Test
    func inPlaceProgressAndCollapsibleActiveRows() {
        let controller = UnifiedPopoverController()
        defer { controller.hide() }

        // 1. Single-file progress ticks preserve subview identity in-place
        let singleID = UUID()
        controller.showProgress(TransferProgress(
            transferID: singleID,
            direction: .upload,
            filename: "single.png",
            deviceName: "Pixel 9",
            bytesTransferred: 250,
            totalBytes: 1_000
        ))
        let singleSubviews = controller.contentStackSubviewIdentifiers
        #expect(controller.progressHeaderText == "↑ Sending")
        #expect(controller.progressDetailText == "single.png • Pixel 9")
        #expect(controller.cancelProgressButtonTitle == "Cancel")
        #expect(controller.isActiveFilesToggleHidden)
        #expect(controller.isActiveFilesStackHidden)

        // Immediate completion tick (< 0.1s) renders immediately without rebuilding contentStack
        controller.showProgress(TransferProgress(
            transferID: singleID,
            direction: .upload,
            filename: "single.png",
            deviceName: "Pixel 9",
            bytesTransferred: 1_000,
            totalBytes: 1_000
        ))
        #expect(controller.contentStackSubviewIdentifiers == singleSubviews)
        #expect(controller.progressMetricsText.hasPrefix("100%"))

        // 2. Multi-file progress layout & collapsible disclosure
        let jobID = UUID()
        let a1 = ActiveFileProgress(id: UUID(), filename: "f1.bin", bytesTransferred: 50, totalBytes: 100)
        let a2 = ActiveFileProgress(id: UUID(), filename: "f2.bin", bytesTransferred: 25, totalBytes: 100)
        let a3 = ActiveFileProgress(id: UUID(), filename: "f3.bin", bytesTransferred: 0, totalBytes: 100)

        controller.showProgress(TransferProgress(
            transferID: jobID,
            direction: .upload,
            filename: "f1.bin + 4 more",
            deviceName: "Pixel 9",
            bytesTransferred: 175,
            totalBytes: 500,
            totalFiles: 5,
            completedFiles: 1,
            failedFiles: 0,
            activeFiles: [a1, a2, a3]
        ))
        let multiSubviews = controller.contentStackSubviewIdentifiers
        #expect(controller.progressHeaderText == "↑ Sending • 1 of 5 done • 4 remaining")
        #expect(controller.progressDetailText == "To Pixel 9")
        #expect(controller.cancelProgressButtonTitle == "Cancel All")
        #expect(!controller.isActiveFilesToggleHidden)
        #expect(!controller.isActiveFilesExpandedState)
        #expect(controller.activeFilesToggleTitle == "▸ 3 active")
        #expect(controller.isActiveFilesStackHidden)
        #expect(controller.visibleActiveFileRowCount == 0)

        // Expand disclosure -> shows 3 active rows
        controller.toggleActiveFilesDisclosure()
        #expect(controller.isActiveFilesExpandedState)
        #expect(controller.activeFilesToggleTitle == "▾ 3 active")
        #expect(!controller.isActiveFilesStackHidden)
        #expect(controller.visibleActiveFileRowCount == 3)
        #expect(controller.visibleActiveFileRowTexts == ["f1.bin 50%", "f2.bin 25%", "f3.bin 0%"])

        // Immediate structural change (within 0.1s) updates in-place without rebuilding stack
        let a2Updated = ActiveFileProgress(id: a2.id, filename: "f2.bin", bytesTransferred: 80, totalBytes: 100)
        let a4 = ActiveFileProgress(id: UUID(), filename: "f4.bin", bytesTransferred: 10, totalBytes: 100)
        controller.showProgress(TransferProgress(
            transferID: jobID,
            direction: .upload,
            filename: "f1.bin + 4 more",
            deviceName: "Pixel 9",
            bytesTransferred: 290,
            totalBytes: 500,
            totalFiles: 5,
            completedFiles: 2,
            failedFiles: 1,
            activeFiles: [a2Updated, a4]
        ))
        #expect(controller.contentStackSubviewIdentifiers == multiSubviews)
        #expect(controller.progressHeaderText == "↑ Sending • 2 of 5 done • 2 remaining (1 failed)")
        #expect(controller.activeFilesToggleTitle == "▾ 2 active")
        #expect(controller.visibleActiveFileRowCount == 2)
        #expect(controller.visibleActiveFileRowTexts == ["f2.bin 80%", "f4.bin 10%"])

        // Collapse disclosure cleanly
        controller.toggleActiveFilesDisclosure()
        #expect(!controller.isActiveFilesExpandedState)
        #expect(controller.activeFilesToggleTitle == "▸ 2 active")
        #expect(controller.isActiveFilesStackHidden)
        #expect(controller.visibleActiveFileRowCount == 0)
    }

    @MainActor
    @Test
    func persistentRetryableFailureCardAndStandardToasts() {
        let controller = UnifiedPopoverController()
        defer { controller.hide() }

        var retriedOutcome: TransferOutcome?
        controller.onRetryFailedTransfer = { outcome in
            retriedOutcome = outcome
        }

        // 1. Retryable partial failure -> persistent failure card (no toastTimer) + Retry Failed button
        let retryOutcome = TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "a.bin + 3 more",
            deviceName: "Pixel 9",
            success: false,
            message: "Sent 2 of 4 files (2 failed)",
            totalFiles: 4,
            succeededFiles: 2,
            failedItems: [
                FailedTransferItem(url: URL(fileURLWithPath: "/tmp/b.bin"), filename: "b.bin", reason: "Insufficient storage"),
                FailedTransferItem(url: URL(fileURLWithPath: "/tmp/d.bin"), filename: "d.bin", reason: "Device disconnected")
            ],
            targetSessionIDs: [UUID()],
            cancelled: false
        )
        controller.showOutcome(retryOutcome)
        #expect(controller.toastTitleText == "Sent 2 of 4 files (2 failed)")
        #expect(controller.toastMessageText == "Pixel 9")
        #expect(controller.failedItemTexts == [
            "• b.bin — Insufficient storage",
            "• d.bin — Device disconnected"
        ])
        #expect(controller.isRetryFailedButtonVisible)
        #expect(!controller.isToastTimerScheduled)

        controller.triggerRetryFailed()
        #expect(retriedOutcome == retryOutcome)
        if case .hidden = controller.state {} else {
            Issue.record("Expected triggerRetryFailed to hide popover before invoking retry callback")
        }

        // 2. Multi-file success toast schedules auto-dismiss timer
        controller.showOutcome(TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "a.bin + 4 more",
            deviceName: "Pixel 9",
            success: true,
            message: "Sent",
            totalFiles: 5,
            succeededFiles: 5
        ))
        #expect(controller.toastTitleText == "Sent 5 files")
        #expect(controller.toastMessageText == "Pixel 9")
        #expect(!controller.isRetryFailedButtonVisible)
        #expect(controller.isToastTimerScheduled)

        // 3. Cancelled multi-file toast schedules auto-dismiss timer
        controller.showOutcome(TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "a.bin + 4 more",
            deviceName: "Pixel 9",
            success: false,
            message: "Cancelled (1 of 5 sent)",
            totalFiles: 5,
            succeededFiles: 1,
            cancelled: true
        ))
        #expect(controller.toastTitleText == "Transfer Cancelled")
        #expect(controller.toastMessageText == "Cancelled (1 of 5 sent)")
        #expect(!controller.isRetryFailedButtonVisible)
        #expect(controller.isToastTimerScheduled)

        // 4. More than 3 failed items truncates list with "+N more"
        let fiveFailed = (1...5).map { idx in
            FailedTransferItem(
                url: URL(fileURLWithPath: "/tmp/fail\(idx).bin"),
                filename: "fail\(idx).bin",
                reason: "Reason \(idx)"
            )
        }
        controller.showOutcome(TransferOutcome(
            transferID: UUID(),
            direction: .upload,
            filename: "fail1.bin + 4 more",
            deviceName: "Pixel 9",
            success: false,
            message: "Failed",
            totalFiles: 5,
            succeededFiles: 0,
            failedItems: fiveFailed,
            targetSessionIDs: [UUID()],
            cancelled: false
        ))
        #expect(controller.toastTitleText == "Send Failed (5 files)")
        #expect(controller.failedItemTexts == [
            "• fail1.bin — Reason 1",
            "• fail2.bin — Reason 2",
            "• fail3.bin — Reason 3",
            "• +2 more"
        ])
        #expect(controller.isRetryFailedButtonVisible)
        #expect(!controller.isToastTimerScheduled)
    }

    @MainActor
    @Test
    func rapidModeTransitions() async throws {
        let client = ConnectedClientInfo(id: UUID(), name: "Pixel 9", freeBytes: 500_000_000)
        let controller = UnifiedPopoverController(
            pairingURIProvider: { "tailclip://pair?host=100.64.0.1&port=9913&token=abc&name=Mac" }
        )
        defer { controller.hide() }

        let urls = [
            URL(fileURLWithPath: "/tmp/r1.bin"),
            URL(fileURLWithPath: "/tmp/r2.bin")
        ]
        let item = HUDConfirmItem(content: .file(
            urls: urls,
            stagedData: nil,
            filename: "r1.bin",
            mime: "application/octet-stream",
            size: 2_048
        ))

        controller.showConfirm(item: item, clients: [client])
        controller.triggerSend()

        // Wait past 0.18s preparing fade-out so indeterminate preparing renders first, then real progress
        try await Task.sleep(nanoseconds: 240_000_000)

        let job1 = UUID()
        controller.showProgress(TransferProgress(
            transferID: job1,
            direction: .upload,
            filename: "r1.bin + 1 more",
            deviceName: "Pixel 9",
            bytesTransferred: 512,
            totalBytes: 2_048,
            totalFiles: 2,
            completedFiles: 0,
            failedFiles: 0,
            activeFiles: [
                ActiveFileProgress(id: UUID(), filename: "r1.bin", bytesTransferred: 512, totalBytes: 1_024),
                ActiveFileProgress(id: UUID(), filename: "r2.bin", bytesTransferred: 0, totalBytes: 1_024)
            ]
        ))
        controller.toggleActiveFilesDisclosure()
        #expect(controller.isActiveFilesExpandedState)
        #expect(controller.containerAlphaValue == 1.0)
        #expect(controller.contentStackAlphaValue == 1.0)

        // Retryable failure -> retry -> new job resets disclosure collapsed
        let retryOutcome = TransferOutcome(
            transferID: job1,
            direction: .upload,
            filename: "r1.bin + 1 more",
            deviceName: "Pixel 9",
            success: false,
            message: "Sent 1 of 2 files (1 failed)",
            totalFiles: 2,
            succeededFiles: 1,
            failedItems: [FailedTransferItem(url: urls[1], filename: "r2.bin", reason: "Device disconnected")],
            targetSessionIDs: [client.id],
            cancelled: false
        )
        controller.onRetryFailedTransfer = { _ in
            let job2 = UUID()
            controller.showProgress(TransferProgress(
                transferID: job2,
                direction: .upload,
                filename: "r2.bin",
                deviceName: "Pixel 9",
                bytesTransferred: 0,
                totalBytes: 1_024,
                totalFiles: 1,
                completedFiles: 0,
                failedFiles: 0,
                activeFiles: [ActiveFileProgress(id: UUID(), filename: "r2.bin", bytesTransferred: 0, totalBytes: 1_024)]
            ))
        }
        controller.showOutcome(retryOutcome)
        controller.triggerRetryFailed()
        #expect(!controller.isActiveFilesExpandedState)
        if case .progress(let p2) = controller.state {
            #expect(p2.filename == "r2.bin")
        } else {
            Issue.record("Expected retry callback to transition cleanly into .progress")
        }

        // Hide -> Pairing QR -> menuWillOpen closes
        controller.hide()
        controller.showPairingQR()
        #expect(controller.popoverBehavior == .transient)
        controller.handleMenuWillOpen()
        if case .hidden = controller.state {} else {
            Issue.record("Expected .hidden after menuWillOpen")
        }
    }

    @MainActor
    @Test
    func staleProgressAfterOutcomeDoesNotResurrectProgress() {
        let controller = UnifiedPopoverController()
        defer { controller.hide() }

        // Regression probe: late in-flight showProgress arriving after showOutcome for the SAME transferID
        // (e.g. Cancel All on main thread racing with HTTPWebSocketServer.queue progress tick) must NOT resurrect .progress
        let cancelledJobID = UUID()
        let activeTick = TransferProgress(
            transferID: cancelledJobID,
            direction: .upload,
            filename: "r1.bin + 1 more",
            deviceName: "Pixel 9",
            bytesTransferred: 1_024,
            totalBytes: 2_048,
            totalFiles: 2,
            completedFiles: 1,
            failedFiles: 0,
            activeFiles: [ActiveFileProgress(id: UUID(), filename: "r2.bin", bytesTransferred: 0, totalBytes: 1_024)]
        )
        controller.showProgress(activeTick)
        controller.showOutcome(TransferOutcome(
            transferID: cancelledJobID,
            direction: .upload,
            filename: "r1.bin + 1 more",
            deviceName: "Pixel 9",
            success: false,
            message: "Cancelled (1 of 2 sent)",
            totalFiles: 2,
            succeededFiles: 1,
            cancelled: true
        ))

        // Simulate late queued DispatchQueue.main.async progress tick for the already-cancelled job
        controller.showProgress(activeTick)
        if case .toast(let outcome) = controller.state {
            #expect(outcome.transferID == cancelledJobID)
            #expect(outcome.cancelled)
        } else {
            Issue.record("Late showProgress for already-finished transferID \(cancelledJobID) overwrote .toast back to \(controller.state)")
        }
        #expect(controller.isToastTimerScheduled)
    }
}
