import AppKit
import Foundation

public class PhotoGridItem: NSCollectionViewItem {
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    public private(set) var mediaItem: MediaItem?

    public override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 160))
        container.wantsLayer = true
        container.layer?.cornerRadius = 6
        container.layer?.masksToBounds = true
        
        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        container.addSubview(imageView)
        self.imageView = imageView

        badgeContainer.wantsLayer = true
        badgeContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        badgeContainer.layer?.cornerRadius = 4
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        
        badgeLabel.textColor = .white
        badgeLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badgeLabel)
        
        NSLayoutConstraint.activate([
            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 2),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -2),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 4),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -4)
        ])
        
        container.addSubview(badgeContainer)
        
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: container.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            
            badgeContainer.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            badgeContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6)
        ])

        self.view = container
    }

    public override var isSelected: Bool {
        didSet {
            updateSelectionBorder()
        }
    }

    private func updateSelectionBorder() {
        view.layer?.borderWidth = isSelected ? 2.5 : 0
        view.layer?.borderColor = isSelected ? NSColor.controlAccentColor.cgColor : nil
    }

    public func configure(with item: MediaItem, thumbnail: NSImage?) {
        self.mediaItem = item
        self.imageView?.image = thumbnail
        
        if item.isVideo {
            let secs = max(0, item.durationMs / 1000)
            badgeLabel.stringValue = "▶ \(secs / 60):\(String(format: "%02d", secs % 60))"
            badgeContainer.isHidden = false
        } else {
            badgeContainer.isHidden = true
        }
    }

    public func configure(item: MediaItem, cgImage: CGImage?) {
        let image = cgImage.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        configure(with: item, thumbnail: image)
    }
}
