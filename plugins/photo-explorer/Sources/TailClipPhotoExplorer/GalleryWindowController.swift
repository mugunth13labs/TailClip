import Foundation
import AppKit
import UniformTypeIdentifiers

public class GalleryWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate, NSCollectionViewDelegateFlowLayout, NSSearchFieldDelegate {
    public var onWindowClosed: (() -> Void)?

    private var apiClient: PhotoAPIClient?
    private var devices: [ConnectedPhotoDevice] = []
    private var activeDevice: ConnectedPhotoDevice?

    private var allItems: [MediaItem] = []
    private var displayedItems: [MediaItem] = []
    private var albums: [AlbumInfo] = []
    
    // Sectioning grouped by Day ("yyyy-MM-dd", sorted newest day first)
    private struct SectionGroup {
        let dateKey: String
        let displayTitle: String
        var items: [MediaItem]
    }
    private var sections: [SectionGroup] = []

    private var selectedAlbumId: String? = nil // nil = All Media, "videos" = Videos, else album id
    private var searchQuery: String = ""
    private var columnCount: Int = 6

    // UI Components
    private let splitView = NSSplitView()
    private let sidebarScrollView = NSScrollView()
    private let sidebarStackView = NSStackView()
    private let gridScrollView = NSScrollView()
    private let collectionView = NSCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()

    private let quickLookOverlay = QuickLookOverlayView()
    private var isQuickLookActive = false

    private let viewportQueue = ViewportQueueManager()
    private var localEventMonitor: Any?

    // Toolbar items
    private let devicePopup = NSPopUpButton()
    private let zoomSlider = NSSlider()
    private let searchField = NSSearchField()
    private let metadataPopover = NSPopover()
    private let metadataPopoverController = MetadataPopoverController()

    // Date Scrubber
    private let dateScrubber = NSSlider()
    private let dateTooltip = NSTextField(wrappingLabelWithString: "")

    private var maxModifiedMs: Int64 = 0

    public convenience init(apiClient: PhotoAPIClient?) {
        let win = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1024, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Photo Explorer"
        win.minSize = NSSize(width: 780, height: 520)
        self.init(window: win)
        self.apiClient = apiClient
        win.delegate = self

        setupToolbar()
        setupMainLayout()
        setupEventMonitor()

        viewportQueue.onBatchReady = { [weak self] ids in
            self?.fetchThumbBatch(ids: ids)
        }
    }

    deinit {
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Toolbar Setup
    private func setupToolbar() {
        guard let window = window else { return }
        let toolbar = NSToolbar(identifier: "GalleryToolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return [
            NSToolbarItem.Identifier("DevicePicker"),
            NSToolbarItem.Identifier("ZoomSlider"),
            .flexibleSpace,
            NSToolbarItem.Identifier("SearchField"),
            NSToolbarItem.Identifier("InfoButton"),
            NSToolbarItem.Identifier("SaveButton"),
            NSToolbarItem.Identifier("RefreshButton")
        ]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier.rawValue {
        case "DevicePicker":
            devicePopup.target = self
            devicePopup.action = #selector(deviceSelectionChanged(_:))
            devicePopup.translatesAutoresizingMaskIntoConstraints = false
            item.view = devicePopup
            item.label = "Device"
        case "ZoomSlider":
            zoomSlider.minValue = 3
            zoomSlider.maxValue = 10
            zoomSlider.intValue = Int32(columnCount)
            zoomSlider.target = self
            zoomSlider.action = #selector(zoomSliderChanged(_:))
            zoomSlider.translatesAutoresizingMaskIntoConstraints = false
            zoomSlider.widthAnchor.constraint(equalToConstant: 120).isActive = true
            item.view = zoomSlider
            item.label = "Zoom"
        case "SearchField":
            searchField.delegate = self
            searchField.placeholderString = "Search Photos..."
            searchField.translatesAutoresizingMaskIntoConstraints = false
            searchField.widthAnchor.constraint(equalToConstant: 180).isActive = true
            item.view = searchField
            item.label = "Search"
        case "InfoButton":
            let btn = NSButton(title: "", image: NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Info") ?? NSImage(), target: self, action: #selector(toggleInfoPopover(_:)))
            btn.bezelStyle = .texturedRounded
            item.view = btn
            item.label = "Info"
        case "SaveButton":
            let btn = NSButton(title: "", image: NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "Save") ?? NSImage(), target: self, action: #selector(saveSelectedToDownloads(_:)))
            btn.bezelStyle = .texturedRounded
            item.view = btn
            item.label = "Save"
        case "RefreshButton":
            let btn = NSButton(title: "", image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh") ?? NSImage(), target: self, action: #selector(refreshAction(_:)))
            btn.bezelStyle = .texturedRounded
            item.view = btn
            item.label = "Refresh"
        default:
            return nil
        }
        return item
    }

    // MARK: - Main Layout
    private func setupMainLayout() {
        guard let window = window else { return }
        let contentView = window.contentView!

        splitView.frame = contentView.bounds
        splitView.autoresizingMask = [.width, .height]
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        // Sidebar
        sidebarScrollView.hasVerticalScroller = true
        sidebarScrollView.autoresizingMask = [.width, .height]
        
        sidebarStackView.orientation = .vertical
        sidebarStackView.alignment = .leading
        sidebarStackView.spacing = 4
        sidebarStackView.edgeInsets = NSEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        
        let sidebarClip = NSClipView()
        sidebarClip.documentView = sidebarStackView
        sidebarClip.autoresizingMask = [.width, .height]
        sidebarScrollView.contentView = sidebarClip
        splitView.addArrangedSubview(sidebarScrollView)

        // Right Pane (Grid + Date Scrubber)
        let rightContainer = NSView(frame: .zero)
        rightContainer.wantsLayer = true

        flowLayout.minimumInteritemSpacing = 4
        flowLayout.minimumLineSpacing = 4
        flowLayout.sectionInset = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        flowLayout.sectionHeadersPinToVisibleBounds = true
        flowLayout.headerReferenceSize = NSSize(width: 100, height: 30)

        collectionView.collectionViewLayout = flowLayout
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.register(PhotoGridItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("PhotoGridItem"))
        collectionView.register(SectionHeaderView.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: NSUserInterfaceItemIdentifier("SectionHeader"))

        gridScrollView.hasVerticalScroller = true
        gridScrollView.autoresizingMask = [.width, .height]
        gridScrollView.documentView = collectionView
        gridScrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(gridBoundsDidChange(_:)), name: NSView.boundsDidChangeNotification, object: gridScrollView.contentView)

        gridScrollView.frame = rightContainer.bounds
        rightContainer.addSubview(gridScrollView)

        // Quick Look Overlay
        quickLookOverlay.frame = rightContainer.bounds
        quickLookOverlay.autoresizingMask = [.width, .height]
        quickLookOverlay.isHidden = true
        quickLookOverlay.onClose = { [weak self] in
            self?.closeQuickLook()
        }
        rightContainer.addSubview(quickLookOverlay)

        // Date Scrubber
        dateScrubber.isVertical = true
        dateScrubber.minValue = 0
        dateScrubber.maxValue = 1
        dateScrubber.doubleValue = 0
        dateScrubber.target = self
        dateScrubber.action = #selector(dateScrubberChanged(_:))
        dateScrubber.translatesAutoresizingMaskIntoConstraints = false
        rightContainer.addSubview(dateScrubber)

        dateTooltip.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        dateTooltip.textColor = .white
        dateTooltip.backgroundColor = NSColor.black.withAlphaComponent(0.7)
        dateTooltip.isBezeled = false
        dateTooltip.isEditable = false
        dateTooltip.drawsBackground = true
        dateTooltip.isHidden = true
        dateTooltip.translatesAutoresizingMaskIntoConstraints = false
        rightContainer.addSubview(dateTooltip)

        NSLayoutConstraint.activate([
            dateScrubber.trailingAnchor.constraint(equalTo: rightContainer.trailingAnchor, constant: -4),
            dateScrubber.topAnchor.constraint(equalTo: rightContainer.topAnchor, constant: 40),
            dateScrubber.bottomAnchor.constraint(equalTo: rightContainer.bottomAnchor, constant: -40),
            dateScrubber.widthAnchor.constraint(equalToConstant: 20),

            dateTooltip.trailingAnchor.constraint(equalTo: dateScrubber.leadingAnchor, constant: -8),
            dateTooltip.centerYAnchor.constraint(equalTo: dateScrubber.centerYAnchor)
        ])

        splitView.addArrangedSubview(rightContainer)
        contentView.addSubview(splitView)

        // Initial layout sizing
        splitView.setPosition(200, ofDividerAt: 0)
        recomputeItemSize()

        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleCollectionDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        collectionView.addGestureRecognizer(doubleClick)
    }

    @objc private func handleCollectionDoubleClick(_ gesture: NSClickGestureRecognizer) {
        let point = gesture.location(in: collectionView)
        if let indexPath = collectionView.indexPathForItem(at: point) {
            collectionView.selectionIndexPaths = [indexPath]
            openQuickLook()
        }
    }

    // MARK: - Event Monitoring
    private func setupEventMonitor() {
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, let window = self.window, window.isKeyWindow else { return event }
            // Ignore if typing in search field
            if self.searchField.currentEditor() != nil {
                return event
            }

            let keyCode = event.keyCode
            // Spacebar (49)
            if keyCode == 49 {
                if self.isQuickLookActive {
                    self.closeQuickLook()
                } else {
                    self.openQuickLook()
                }
                return nil
            }
            // Esc (53)
            if keyCode == 53 {
                if self.isQuickLookActive {
                    self.closeQuickLook()
                    return nil
                }
            }
            // Arrow Keys when Quick Look active
            if self.isQuickLookActive {
                if keyCode == 123 { // Left / Previous
                    self.stepQuickLook(-1)
                    return nil
                } else if keyCode == 124 { // Right / Next
                    self.stepQuickLook(1)
                    return nil
                }
            }

            let flags = event.modifierFlags
            if flags.contains(.command) {
                switch event.charactersIgnoringModifiers {
                case "i":
                    self.toggleInfoPopover(nil)
                    return nil
                case "s":
                    self.saveSelectedToDownloads(nil)
                    return nil
                case "r":
                    self.refreshAction(nil)
                    return nil
                case "c":
                    self.copySelectedToPasteboard(nil)
                    return nil
                default:
                    break
                }
            }
            return event
        }
    }

    // MARK: - Device & Data Management
    public func updateDevices(_ newDevices: [ConnectedPhotoDevice], selectDeviceId: String?) {
        self.devices = newDevices
        devicePopup.removeAllItems()
        for dev in newDevices {
            let title = dev.accessMode == "partial" ? "\(dev.name) (Selected Photos)" : dev.name
            devicePopup.addItem(withTitle: title)
            devicePopup.lastItem?.representedObject = dev
        }

        guard !newDevices.isEmpty else { return }
        let target: ConnectedPhotoDevice
        if let selectId = selectDeviceId, let found = newDevices.first(where: { $0.id == selectId }) {
            target = found
        } else if let active = activeDevice, newDevices.contains(where: { $0.id == active.id }) {
            target = active
        } else {
            target = newDevices[0]
        }

        if let idx = newDevices.firstIndex(where: { $0.id == target.id }) {
            devicePopup.selectItem(at: idx)
        }
        setActiveDevice(target)
    }

    private func setActiveDevice(_ device: ConnectedPhotoDevice) {
        self.activeDevice = device
        apiClient?.updateConnection(host: device.host, port: device.port, tokenPath: ProcessInfo.processInfo.environment["TAILCLIP_TOKEN_PATH"] ?? "")
        loadData(deviceId: device.id)
    }

    @objc private func deviceSelectionChanged(_ sender: NSPopUpButton) {
        guard let dev = sender.selectedItem?.representedObject as? ConnectedPhotoDevice else { return }
        setActiveDevice(dev)
    }

    public func loadData(deviceId: String) {
        PhotoCacheManager.shared.setDeviceId(deviceId)

        // 1. Warm cache from index snapshot
        if let cachedItems = PhotoCacheManager.shared.loadIndexSnapshot(deviceId: deviceId) {
            self.allItems = cachedItems
            computeMaxModified()
            filterAndSectionItems()
            collectionView.reloadData()
        }

        // 2. Fetch Albums
        apiClient?.fetchAlbumsResponse { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let resp = response {
                    self.albums = resp.albums
                    self.rebuildSidebar()
                }
            }
        }

        // 3. Paginated index load
        fetchAllPages(deviceId: deviceId, cursor: nil, since: 0)
    }

    private func fetchAllPages(deviceId: String, cursor: String?, since: Int64) {
        apiClient?.fetchIndexPage(sinceModifiedMs: since, cursor: cursor, limit: 500) { [weak self] items, nextCursor, hasMore in
            guard let self = self, let newItems = items else { return }
            DispatchQueue.main.async {
                if since > 0 {
                    // Delta merge: deduplicate by id
                    var map = Dictionary(uniqueKeysWithValues: self.allItems.map { ($0.id, $0) })
                    for item in newItems {
                        map[item.id] = item
                    }
                    self.allItems = Array(map.values).sorted {
                        if $0.effectiveDateMs != $1.effectiveDateMs {
                            return $0.effectiveDateMs > $1.effectiveDateMs
                        }
                        return $0.id > $1.id
                    }
                } else if cursor == nil {
                    self.allItems = newItems.sorted {
                        if $0.effectiveDateMs != $1.effectiveDateMs {
                            return $0.effectiveDateMs > $1.effectiveDateMs
                        }
                        return $0.id > $1.id
                    }
                } else {
                    self.allItems.append(contentsOf: newItems)
                    self.allItems.sort {
                        if $0.effectiveDateMs != $1.effectiveDateMs {
                            return $0.effectiveDateMs > $1.effectiveDateMs
                        }
                        return $0.id > $1.id
                    }
                }

                self.computeMaxModified()
                PhotoCacheManager.shared.saveIndexSnapshot(deviceId: deviceId, items: self.allItems)
                self.filterAndSectionItems()
                self.collectionView.reloadData()
                self.triggerViewportQueue()

                if hasMore, let nextCursor = nextCursor, !nextCursor.isEmpty {
                    self.fetchAllPages(deviceId: deviceId, cursor: nextCursor, since: since)
                }
            }
        }
    }

    private func computeMaxModified() {
        maxModifiedMs = allItems.map { $0.modifiedMs }.max() ?? 0
    }

    // MARK: - Filtering & Sectioning
    private func filterAndSectionItems() {
        let filtered: [MediaItem]
        if let albumId = selectedAlbumId {
            if albumId == "videos" {
                filtered = allItems.filter { $0.isVideo }
            } else {
                filtered = allItems.filter { $0.bucketId == albumId }
            }
        } else {
            filtered = allItems
        }

        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let searched: [MediaItem]
        if query.isEmpty {
            searched = filtered
        } else {
            searched = filtered.filter { item in
                item.name.lowercased().contains(query) || item.bucketName.lowercased().contains(query)
            }
        }

        displayedItems = searched

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"

        var groups: [String: [MediaItem]] = [:]
        var orderKeys: [String] = []

        for item in displayedItems {
            let date = Date(timeIntervalSince1970: TimeInterval(item.effectiveDateMs) / 1000.0)
            let key = dateFormatter.string(from: date)
            if groups[key] == nil {
                groups[key] = []
                orderKeys.append(key)
            }
            groups[key]?.append(item)
        }

        orderKeys.sort(by: >)

        let displayFormatter = DateFormatter()
        displayFormatter.dateFormat = "EEE, MMM d, yyyy"

        var newSections: [SectionGroup] = []
        for key in orderKeys {
            guard let groupItems = groups[key] else { continue }
            let sampleDate = Date(timeIntervalSince1970: TimeInterval(groupItems[0].effectiveDateMs) / 1000.0)
            let title = displayFormatter.string(from: sampleDate)
            newSections.append(SectionGroup(dateKey: key, displayTitle: title, items: groupItems))
        }

        self.sections = newSections
    }

    // MARK: - Sidebar Building
    private func rebuildSidebar() {
        sidebarStackView.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let totalCount = allItems.count
        let videoCount = allItems.filter { $0.isVideo }.count

        addSidebarButton(title: "All Media (\(totalCount))", identifier: nil, icon: "photo.stack")
        addSidebarButton(title: "Videos (\(videoCount))", identifier: "videos", icon: "video")

        let headerLabel = NSTextField(labelWithString: "ALBUMS")
        headerLabel.font = NSFont.systemFont(ofSize: 10, weight: .bold)
        headerLabel.textColor = .secondaryLabelColor
        sidebarStackView.addArrangedSubview(headerLabel)

        for album in albums {
            addSidebarButton(title: "\(album.name) (\(album.count))", identifier: album.id, icon: "folder")
        }
    }

    private func addSidebarButton(title: String, identifier: String?, icon: String) {
        let btn = NSButton(title: title, target: self, action: #selector(sidebarButtonClicked(_:)))
        btn.bezelStyle = .rounded
        btn.isBordered = false
        btn.alignment = .left
        btn.tag = identifier == nil ? 0 : (identifier == "videos" ? -1 : 1)
        btn.identifier = NSUserInterfaceItemIdentifier(identifier ?? "all")
        if let img = NSImage(systemSymbolName: icon, accessibilityDescription: nil) {
            btn.image = img
            btn.imagePosition = .imageLeft
        }
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.widthAnchor.constraint(equalTo: sidebarStackView.widthAnchor, constant: -16).isActive = true
        sidebarStackView.addArrangedSubview(btn)
    }

    @objc private func sidebarButtonClicked(_ sender: NSButton) {
        let rawId = sender.identifier?.rawValue
        if rawId == "all" {
            selectedAlbumId = nil
        } else if rawId == "videos" {
            selectedAlbumId = "videos"
        } else {
            selectedAlbumId = rawId
        }
        filterAndSectionItems()
        collectionView.reloadData()
        triggerViewportQueue()
    }

    // MARK: - Zoom & Layout
    @objc private func zoomSliderChanged(_ sender: NSSlider) {
        columnCount = Int(sender.intValue)
        recomputeItemSize()
    }

    private func recomputeItemSize() {
        let contentWidth = gridScrollView.contentSize.width - 20
        guard contentWidth > 0 else { return }
        let spacing: CGFloat = 4
        let totalSpacing = spacing * CGFloat(columnCount - 1)
        let itemWidth = max(40, (contentWidth - totalSpacing) / CGFloat(columnCount))
        flowLayout.itemSize = NSSize(width: itemWidth, height: itemWidth)
        flowLayout.invalidateLayout()
    }

    public func windowDidResize(_ notification: Notification) {
        recomputeItemSize()
    }

    // MARK: - Viewport Queue & Scrolling
    @objc private func gridBoundsDidChange(_ notification: Notification) {
        triggerViewportQueue()
        updateDateScrubberPosition()
    }

    private func triggerViewportQueue() {
        let visibleIndexPaths = collectionView.indexPathsForVisibleItems()
        var visibleIDs: [Int64] = []
        for indexPath in visibleIndexPaths {
            guard indexPath.section < sections.count, indexPath.item < sections[indexPath.section].items.count else { continue }
            let item = sections[indexPath.section].items[indexPath.item]
            if PhotoCacheManager.shared.getCachedImage(mediaId: item.id, modifiedMs: item.modifiedMs) == nil {
                visibleIDs.append(item.id)
            }
        }
        viewportQueue.setPriorityIDs(visibleIDs)
    }

    private func fetchThumbBatch(ids: [Int64]) {
        guard !ids.isEmpty else { return }
        apiClient?.fetchThumbs(ids: ids) { [weak self] records in
            guard let self = self else { return }
            for record in records {
                if record.status == 0, let jpeg = record.jpegData {
                    if let item = self.allItems.first(where: { $0.id == record.mediaId }) {
                        PhotoCacheManager.shared.storeThumbnail(mediaId: item.id, modifiedMs: item.modifiedMs, jpegData: jpeg)
                    }
                }
            }
            DispatchQueue.main.async {
                let visiblePaths = self.collectionView.indexPathsForVisibleItems()
                for path in visiblePaths {
                    guard path.section < self.sections.count, path.item < self.sections[path.section].items.count else { continue }
                    let item = self.sections[path.section].items[path.item]
                    if records.contains(where: { $0.mediaId == item.id }),
                       let cell = self.collectionView.item(at: path) as? PhotoGridItem {
                        let cgImage = PhotoCacheManager.shared.getCachedImage(mediaId: item.id, modifiedMs: item.modifiedMs)
                        cell.configure(item: item, cgImage: cgImage)
                    }
                }
            }
        }
    }

    // MARK: - Date Scrubber
    private func updateDateScrubberPosition() {
        guard !sections.isEmpty else { return }
        let visibleRect = gridScrollView.contentView.documentRect
        let visibleBounds = gridScrollView.contentView.bounds
        let scrollY = visibleBounds.origin.y
        let totalHeight = visibleRect.height
        if totalHeight > 0 {
            let progress = Double(scrollY / max(1, totalHeight - visibleBounds.height))
            dateScrubber.doubleValue = min(1.0, max(0.0, progress))
        }
    }

    @objc private func dateScrubberChanged(_ sender: NSSlider) {
        guard !sections.isEmpty else { return }
        let progress = sender.doubleValue
        let targetSection = Int(progress * Double(sections.count - 1))
        if targetSection >= 0 && targetSection < sections.count {
            let title = sections[targetSection].displayTitle
            dateTooltip.stringValue = title
            dateTooltip.isHidden = false

            collectionView.scrollToItems(at: [IndexPath(item: 0, section: targetSection)], scrollPosition: .top)

            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideDateTooltip), object: nil)
            self.perform(#selector(hideDateTooltip), with: nil, afterDelay: 1.5)
        }
    }

    @objc private func hideDateTooltip() {
        dateTooltip.isHidden = true
    }

    // MARK: - NSCollectionViewDataSource & Delegate
    public func numberOfSections(in collectionView: NSCollectionView) -> Int {
        return sections.count
    }

    public func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        guard section < sections.count else { return 0 }
        return sections[section].items.count
    }

    public func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("PhotoGridItem"), for: indexPath) as! PhotoGridItem
        let item = sections[indexPath.section].items[indexPath.item]
        let cgImage = PhotoCacheManager.shared.getCachedImage(mediaId: item.id, modifiedMs: item.modifiedMs)
        cell.configure(item: item, cgImage: cgImage)
        return cell
    }

    public func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> NSView {
        let view = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: NSUserInterfaceItemIdentifier("SectionHeader"), for: indexPath) as! SectionHeaderView
        if indexPath.section < sections.count {
            view.titleLabel.stringValue = sections[indexPath.section].displayTitle
        }
        return view
    }

    public func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
        return !indexPaths.isEmpty
    }

    public func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard indexPath.section < sections.count, indexPath.item < sections[indexPath.section].items.count else { return nil }
        let item = sections[indexPath.section].items[indexPath.item]
        guard let apiClient = apiClient else { return nil }
        return ExportCoordinator.shared.makeFilePromiseProvider(for: item, apiClient: apiClient)
    }

    // MARK: - Quick Look & Navigation
    private func openQuickLook() {
        guard let index = collectionView.selectionIndexPaths.first,
              index.section < sections.count, index.item < sections[index.section].items.count else { return }
        let item = sections[index.section].items[index.item]
        guard let apiClient = apiClient else { return }
        quickLookOverlay.configure(item: item, apiClient: apiClient)
        quickLookOverlay.isHidden = false
        isQuickLookActive = true
    }

    private func closeQuickLook() {
        quickLookOverlay.cleanup()
        quickLookOverlay.isHidden = true
        isQuickLookActive = false
    }

    private func stepQuickLook(_ delta: Int) {
        guard let index = collectionView.selectionIndexPaths.first else { return }
        var currentFlat = -1
        var allFlatItems: [(section: Int, item: Int, media: MediaItem)] = []

        for s in 0..<sections.count {
            for i in 0..<sections[s].items.count {
                if s == index.section && i == index.item {
                    currentFlat = allFlatItems.count
                }
                allFlatItems.append((s, i, sections[s].items[i]))
            }
        }

        guard currentFlat >= 0 else { return }
        let newFlat = max(0, min(allFlatItems.count - 1, currentFlat + delta))
        let target = allFlatItems[newFlat]

        let newPath = IndexPath(item: target.item, section: target.section)
        collectionView.selectionIndexPaths = [newPath]
        collectionView.scrollToItems(at: [newPath], scrollPosition: .centeredVertically)
        quickLookOverlay.configure(item: target.media, apiClient: apiClient!)
    }

    // MARK: - Actions & Shortcuts
    @objc private func toggleInfoPopover(_ sender: Any?) {
        guard let index = collectionView.selectionIndexPaths.first,
              index.section < sections.count, index.item < sections[index.section].items.count else { return }
        let item = sections[index.section].items[index.item]
        metadataPopoverController.item = item

        if metadataPopover.isShown {
            metadataPopover.close()
        } else {
            metadataPopover.contentViewController = metadataPopoverController
            metadataPopover.behavior = .transient
            if let cell = collectionView.item(at: index) {
                metadataPopover.show(relativeTo: cell.view.bounds, of: cell.view, preferredEdge: .minY)
            }
        }
    }

    @objc private func saveSelectedToDownloads(_ sender: Any?) {
        let indexPaths = collectionView.selectionIndexPaths
        var selectedItems: [MediaItem] = []
        for path in indexPaths {
            if path.section < sections.count, path.item < sections[path.section].items.count {
                selectedItems.append(sections[path.section].items[path.item])
            }
        }
        guard !selectedItems.isEmpty, let apiClient = apiClient else { return }
        let downloads = ProcessInfo.processInfo.environment["TAILCLIP_DOWNLOADS"] ?? (NSHomeDirectory() + "/Downloads")
        ExportCoordinator.shared.saveToDownloads(items: selectedItems, apiClient: apiClient, downloadsPath: downloads)
    }

    @objc private func copySelectedToPasteboard(_ sender: Any?) {
        let indexPaths = collectionView.selectionIndexPaths
        var selectedItems: [MediaItem] = []
        for path in indexPaths {
            if path.section < sections.count, path.item < sections[path.section].items.count {
                selectedItems.append(sections[path.section].items[path.item])
            }
        }
        guard !selectedItems.isEmpty, let apiClient = apiClient else { return }
        ExportCoordinator.shared.copyToPasteboard(items: selectedItems, apiClient: apiClient)
    }

    @objc private func refreshAction(_ sender: Any?) {
        guard let device = activeDevice else { return }
        fetchAllPages(deviceId: device.id, cursor: nil, since: maxModifiedMs)
    }

    // MARK: - NSSearchFieldDelegate
    public func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSSearchField {
            searchQuery = field.stringValue
            filterAndSectionItems()
            collectionView.reloadData()
            triggerViewportQueue()
        }
    }

    // MARK: - NSWindowDelegate
    public func windowWillClose(_ notification: Notification) {
        closeQuickLook()
        PhotoCacheManager.shared.purgeMemoryCache()
        NSApp.setActivationPolicy(.accessory)
        onWindowClosed?()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        if let device = activeDevice, maxModifiedMs > 0 {
            fetchAllPages(deviceId: device.id, cursor: nil, since: maxModifiedMs)
        }
    }
}

// MARK: - Section Header View
private class SectionHeaderView: NSView, NSCollectionViewElement {
    public let titleLabel = NSTextField(labelWithString: "")

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95).cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
