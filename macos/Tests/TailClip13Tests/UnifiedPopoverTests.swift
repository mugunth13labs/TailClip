import AppKit
import Foundation
import Testing
@testable import TailClip13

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
            pairingURIProvider: { "tailclip13://pair?host=100.64.0.1&port=9913&token=abc&name=Mac" }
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
            #expect(uri.hasPrefix("tailclip13://pair?"))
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
}
