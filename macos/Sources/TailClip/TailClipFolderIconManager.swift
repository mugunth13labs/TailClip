import AppKit
import Foundation
import UniformTypeIdentifiers

final class TailClipFolderIconManager: @unchecked Sendable {
    private let tailClipRootURL: URL
    private let iconApplier: @Sendable (NSImage, String) -> Bool
    private let lock = NSLock()
    private var observerTokens: [NSObjectProtocol] = []

    init(
        tailClipRootURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("TailClip", isDirectory: true),
        iconApplier: @escaping @Sendable (NSImage, String) -> Bool = { icon, path in
            NSWorkspace.shared.setIcon(icon, forFile: path, options: [])
        }
    ) {
        self.tailClipRootURL = tailClipRootURL
        self.iconApplier = iconApplier
    }

    deinit {
        stopObservingAppearanceChanges()
    }

    /// Ensures `tailClipRootURL` exists and applies the native macOS folder icon with the debossed glyph.
    func applyRootFolderIcon() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: tailClipRootURL.path) {
            try? fm.createDirectory(at: tailClipRootURL, withIntermediateDirectories: true)
        }
        let icon = Self.renderNativeFolderIcon()
        _ = iconApplier(icon, tailClipRootURL.path)
    }

    /// Renders a 512x512 native folder icon composited with the debossed TailClip glyph.
    static func renderNativeFolderIcon(
        baseFolderIcon: NSImage = NSWorkspace.shared.icon(for: .folder),
        glyphImage: NSImage? = loadMenuBarGlyph()
    ) -> NSImage {
        let canvasSize = NSSize(width: 512, height: 512)
        return NSImage(size: canvasSize, flipped: false) { rect in
            baseFolderIcon.draw(in: rect)
            guard let glyph = glyphImage else { return true }

            // Position centered on the lower front face of the macOS folder (~34% width, y: rect.height * 0.25).
            let glyphSide = rect.width * 0.34
            let glyphRect = NSRect(
                x: (rect.width - glyphSide) / 2.0,
                y: rect.height * 0.25,
                width: glyphSide,
                height: glyphSide
            )

            // 1. Draw light bottom bevel (highlight) offset y: -2
            let highlightRect = glyphRect.offsetBy(dx: 0, dy: -2)
            drawDebossedLayer(glyph: glyph, in: highlightRect, color: NSColor.white.withAlphaComponent(0.22))

            // 2. Draw dark translucent fill
            drawDebossedLayer(glyph: glyph, in: glyphRect, color: NSColor.black.withAlphaComponent(0.24))

            return true
        }
    }

    private static func drawDebossedLayer(glyph: NSImage, in targetRect: CGRect, color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }

        let width = max(1, Int(targetRect.width))
        let height = max(1, Int(targetRect.height))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let bitmapContext = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        let nsContext = NSGraphicsContext(cgContext: bitmapContext, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        glyph.draw(in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)), from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        guard let maskImage = bitmapContext.makeImage() else { return }

        context.clip(to: targetRect, mask: maskImage)
        context.setFillColor(color.cgColor)
        context.fill(targetRect)
    }

    /// Loads MenuBarIcon@2x.png / MenuBarIcon.png matching MenuBarController, falling back to doc.on.clipboard SF Symbol.
    static func loadMenuBarGlyph() -> NSImage? {
        if let named = Bundle.main.image(forResource: NSImage.Name("MenuBarIcon")) {
            return (named.copy() as? NSImage) ?? named
        }
        if let url2x = Bundle.main.url(forResource: "MenuBarIcon@2x", withExtension: "png"),
           let img2x = NSImage(contentsOf: url2x) {
            return img2x
        }
        if let url1x = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
           let img1x = NSImage(contentsOf: url1x) {
            return img1x
        }
        return NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "TailClip")
    }

    /// Starts observing macOS interface theme and accent/color variant changes.
    func startObservingAppearanceChanges() {
        lock.lock()
        defer { lock.unlock() }

        guard observerTokens.isEmpty else { return }

        let center = DistributedNotificationCenter.default()
        let token1 = center.addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyRootFolderIcon()
        }

        let token2 = center.addObserver(
            forName: NSNotification.Name("AppleAquaColorVariantChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyRootFolderIcon()
        }

        observerTokens = [token1, token2]
    }

    func stopObservingAppearanceChanges() {
        lock.lock()
        defer { lock.unlock() }

        let center = DistributedNotificationCenter.default()
        for token in observerTokens {
            center.removeObserver(token)
        }
        observerTokens.removeAll()
    }
}
