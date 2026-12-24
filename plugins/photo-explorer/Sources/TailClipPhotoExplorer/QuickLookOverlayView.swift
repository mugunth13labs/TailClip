import AppKit
import AVKit

public class QuickLookOverlayView: NSView {
    private let scrollView = NSScrollView()
    private let imageView = NSImageView()
    private let playerView = AVPlayerView()
    private let fallbackButton = NSButton(title: "Save & Open in Default Player", target: nil, action: nil)
    
    private var imageTask: URLSessionDataTask?
    private var statusObservation: NSKeyValueObservation?
    private var player: AVPlayer?

    private var currentItem: MediaItem?
    private weak var currentAPIClient: PhotoAPIClient?

    public var onClose: () -> Void = {}

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    private func setupViews() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 1.0
        scrollView.maxMagnification = 5.0
        
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        scrollView.documentView = imageView

        playerView.translatesAutoresizingMaskIntoConstraints = false
        playerView.isHidden = true

        fallbackButton.translatesAutoresizingMaskIntoConstraints = false
        fallbackButton.isHidden = true
        fallbackButton.target = self
        fallbackButton.action = #selector(openFallback)

        addSubview(scrollView)
        addSubview(playerView)
        addSubview(fallbackButton)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            playerView.topAnchor.constraint(equalTo: topAnchor),
            playerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            playerView.bottomAnchor.constraint(equalTo: bottomAnchor),

            fallbackButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            fallbackButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDouble(_:)))
        doubleClick.numberOfClicksRequired = 2
        scrollView.addGestureRecognizer(doubleClick)
    }

    @objc private func handleDouble(_ sender: NSClickGestureRecognizer) {
        let newMag = scrollView.magnification == 1.0 ? 2.5 : 1.0
        scrollView.animator().magnification = newMag
    }

    @objc private func openFallback() {
        guard let item = currentItem, let apiClient = currentAPIClient else { return }
        let downloadsPath = NSSearchPathForDirectoriesInDomains(.downloadsDirectory, .userDomainMask, true).first ?? NSTemporaryDirectory()
        ExportCoordinator.shared.saveToDownloads(items: [item], apiClient: apiClient, downloadsPath: downloadsPath)
    }

    public func cleanup() {
        imageTask?.cancel()
        imageTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player = nil
        playerView.player = nil
        currentItem = nil
        currentAPIClient = nil
    }

    public func configure(item: MediaItem, apiClient: PhotoAPIClient) {
        cleanup()
        self.currentItem = item
        self.currentAPIClient = apiClient

        guard let url = apiClient.mediaURL(id: item.id) else { return }

        if let cached = PhotoCacheManager.shared.getCachedImage(mediaId: item.id, modifiedMs: item.modifiedMs) {
            imageView.image = NSImage(cgImage: cached, size: NSSize(width: max(1, item.width), height: max(1, item.height)))
        }

        if item.isVideo {
            scrollView.isHidden = true
            playerView.isHidden = false
            fallbackButton.isHidden = true

            let authHeader = apiClient.authorizedRequest(url: url).value(forHTTPHeaderField: "Authorization") ?? ""
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": authHeader]])
            let playerItem = AVPlayerItem(asset: asset)
            let newPlayer = AVPlayer(playerItem: playerItem)
            self.player = newPlayer
            playerView.player = newPlayer
            newPlayer.play()

            statusObservation = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                if item.status == .failed {
                    DispatchQueue.main.async {
                        self?.fallbackButton.isHidden = false
                    }
                }
            }
        } else {
            scrollView.isHidden = false
            playerView.isHidden = true
            fallbackButton.isHidden = true
            scrollView.magnification = 1.0

            loadFullImage(url: url, apiClient: apiClient)
        }
    }

    private func loadFullImage(url: URL, apiClient: PhotoAPIClient) {
        let request = apiClient.authorizedRequest(url: url)
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self = self, let data = data, error == nil, let image = NSImage(data: data) else { return }
            DispatchQueue.main.async {
                self.imageView.image = image
                self.imageView.frame = NSRect(origin: .zero, size: image.size)
            }
        }
        self.imageTask = task
        task.resume()
    }
}
