import AppKit
import CoreFoundation
import Darwin
import Foundation

final class FinderSidebarBridge: @unchecked Sendable {
    static let overrideIconOSTypeKey = "com.apple.LSSharedFileList.OverrideIcon.OSType"
    static let overrideIconOSTypeValue = "TCLP"

    private typealias CreateFn = @convention(c) (
        UnsafeRawPointer?,
        UnsafeRawPointer,
        UnsafeRawPointer?
    ) -> UnsafeMutableRawPointer?

    private typealias CopySnapshotFn = @convention(c) (
        UnsafeMutableRawPointer,
        UnsafeMutablePointer<UInt32>?
    ) -> UnsafeMutableRawPointer?

    private typealias CopyResolvedURLFn = @convention(c) (
        UnsafeMutableRawPointer,
        UInt32,
        UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?

    private typealias InsertItemURLFn = @convention(c) (
        UnsafeMutableRawPointer,
        UnsafeRawPointer?,
        UnsafeRawPointer?,
        UnsafeRawPointer?,
        UnsafeRawPointer,
        UnsafeRawPointer?,
        UnsafeRawPointer?
    ) -> UnsafeMutableRawPointer?

    private typealias RemoveItemFn = @convention(c) (
        UnsafeMutableRawPointer,
        UnsafeMutableRawPointer
    ) -> Int32

    private struct ResolvedSymbols {
        let create: CreateFn
        let copySnapshot: CopySnapshotFn
        let copyResolvedURL: CopyResolvedURLFn
        let insertItemURL: InsertItemURLFn
        let removeItem: RemoveItemFn
        let favoriteItemsKey: UnsafeRawPointer
        let itemLast: UnsafeRawPointer
    }

    private let lock = NSLock()
    private let tailClipRootURL: URL
    private let symbols: ResolvedSymbols?

    init(tailClipRootURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("TailClip", isDirectory: true)) {
        self.tailClipRootURL = tailClipRootURL
        self.symbols = Self.loadCoreServicesSymbols()
    }

    var isSidebarAPIAvailable: Bool {
        symbols != nil
    }

    /// Ensures `~/TailClip/` exists and applies the bundled TailClip app icon as its custom folder icon.
    func applyRootFolderIcon() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: tailClipRootURL.path) {
            try? fm.createDirectory(at: tailClipRootURL, withIntermediateDirectories: true)
        }
        guard let icon = Self.loadTailClipIcon() else { return }
        _ = NSWorkspace.shared.setIcon(icon, forFile: tailClipRootURL.path, options: [])
    }

    /// Adds a mounted device folder to Finder's Favorites sidebar with the `TCLP` override OSType icon.
    /// Gracefully no-ops if CoreServices `LSSharedFileList` is unavailable.
    @discardableResult
    func addSidebarFavorite(for folderURL: URL, displayName: String? = nil) -> Bool {
        applyRootFolderIcon()

        let normalizedTarget = folderURL.standardizedFileURL
        guard let symbols else { return false }

        lock.lock()
        defer { lock.unlock() }

        guard let listPtr = symbols.create(nil, symbols.favoriteItemsKey, nil) else {
            return false
        }
        defer { Unmanaged<AnyObject>.fromOpaque(listPtr).release() }

        // Avoid adding duplicate sidebar entries for the same mount path.
        if findItem(matching: normalizedTarget, in: listPtr, using: symbols) != nil {
            return true
        }

        let name = (displayName?.isEmpty == false ? displayName! : normalizedTarget.lastPathComponent) as CFString
        let properties: CFDictionary = [
            Self.overrideIconOSTypeKey: Self.overrideIconOSTypeValue
        ] as CFDictionary
        let cfURL = normalizedTarget as CFURL

        let inserted = symbols.insertItemURL(
            listPtr,
            symbols.itemLast,
            Unmanaged.passUnretained(name).toOpaque(),
            nil,
            Unmanaged.passUnretained(cfURL).toOpaque(),
            Unmanaged.passUnretained(properties).toOpaque(),
            nil
        )
        if let inserted {
            Unmanaged<AnyObject>.fromOpaque(inserted).release()
            return true
        }
        return false
    }

    /// Removes a mounted device folder from Finder's Favorites sidebar.
    /// Gracefully no-ops if CoreServices `LSSharedFileList` is unavailable.
    @discardableResult
    func removeSidebarFavorite(for folderURL: URL) -> Bool {
        let normalizedTarget = folderURL.standardizedFileURL
        guard let symbols else { return false }

        lock.lock()
        defer { lock.unlock() }

        guard let listPtr = symbols.create(nil, symbols.favoriteItemsKey, nil) else {
            return false
        }
        defer { Unmanaged<AnyObject>.fromOpaque(listPtr).release() }

        guard let snapshotPtr = symbols.copySnapshot(listPtr, nil) else {
            return false
        }
        let snapshot = Unmanaged<CFArray>.fromOpaque(snapshotPtr).takeRetainedValue()
        let count = CFArrayGetCount(snapshot)
        var removedAny = false

        for index in 0..<count {
            guard let rawItem = CFArrayGetValueAtIndex(snapshot, index) else { continue }
            let itemPtr = UnsafeMutableRawPointer(mutating: rawItem)
            if let resolved = resolveItemURL(itemPtr, using: symbols),
               resolved.standardizedFileURL == normalizedTarget {
                let status = symbols.removeItem(listPtr, itemPtr)
                if status == 0 {
                    removedAny = true
                }
            }
        }
        return removedAny
    }

    // MARK: - Private

    private func findItem(
        matching targetURL: URL,
        in listPtr: UnsafeMutableRawPointer,
        using symbols: ResolvedSymbols
    ) -> UnsafeMutableRawPointer? {
        guard let snapshotPtr = symbols.copySnapshot(listPtr, nil) else {
            return nil
        }
        let snapshot = Unmanaged<CFArray>.fromOpaque(snapshotPtr).takeRetainedValue()
        let count = CFArrayGetCount(snapshot)
        for index in 0..<count {
            guard let rawItem = CFArrayGetValueAtIndex(snapshot, index) else { continue }
            let itemPtr = UnsafeMutableRawPointer(mutating: rawItem)
            if let resolved = resolveItemURL(itemPtr, using: symbols),
               resolved.standardizedFileURL == targetURL {
                return itemPtr
            }
        }
        return nil
    }

    private func resolveItemURL(_ itemPtr: UnsafeMutableRawPointer, using symbols: ResolvedSymbols) -> URL? {
        // kLSSharedFileListNoUserInteraction (1 << 0) | kLSSharedFileListDoNotMountVolumes (1 << 1)
        let flags: UInt32 = 0x3
        guard let urlPtr = symbols.copyResolvedURL(itemPtr, flags, nil) else {
            return nil
        }
        let cfURL = Unmanaged<CFURL>.fromOpaque(urlPtr).takeRetainedValue()
        return cfURL as URL
    }

    private static func loadTailClipIcon() -> NSImage? {
        if let named = Bundle.main.image(forResource: NSImage.Name("AppIcon")) {
            return named
        }
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: icnsURL) {
            return image
        }
        if let pngURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
           let image = NSImage(contentsOf: pngURL) {
            return image
        }
        return NSApp?.applicationIconImage
    }

    private static func loadCoreServicesSymbols() -> ResolvedSymbols? {
        let frameworkPath = "/System/Library/Frameworks/CoreServices.framework/CoreServices"
        guard let handle = dlopen(frameworkPath, RTLD_LAZY) else {
            return nil
        }
        guard let createSym = dlsym(handle, "LSSharedFileListCreate"),
              let snapshotSym = dlsym(handle, "LSSharedFileListCopySnapshot"),
              let resolveSym = dlsym(handle, "LSSharedFileListItemCopyResolvedURL"),
              let insertSym = dlsym(handle, "LSSharedFileListInsertItemURL"),
              let removeSym = dlsym(handle, "LSSharedFileListItemRemove"),
              let favoritesSym = dlsym(handle, "kLSSharedFileListFavoriteItems"),
              let itemLastSym = dlsym(handle, "kLSSharedFileListItemLast") else {
            return nil
        }

        let favoriteItemsKey = favoritesSym.assumingMemoryBound(to: UnsafeRawPointer.self).pointee
        let itemLast = itemLastSym.assumingMemoryBound(to: UnsafeRawPointer.self).pointee

        return ResolvedSymbols(
            create: unsafeBitCast(createSym, to: CreateFn.self),
            copySnapshot: unsafeBitCast(snapshotSym, to: CopySnapshotFn.self),
            copyResolvedURL: unsafeBitCast(resolveSym, to: CopyResolvedURLFn.self),
            insertItemURL: unsafeBitCast(insertSym, to: InsertItemURLFn.self),
            removeItem: unsafeBitCast(removeSym, to: RemoveItemFn.self),
            favoriteItemsKey: favoriteItemsKey,
            itemLast: itemLast
        )
    }
}
