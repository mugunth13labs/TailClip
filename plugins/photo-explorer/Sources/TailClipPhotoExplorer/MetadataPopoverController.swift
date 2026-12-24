import AppKit
import Foundation

public class MetadataPopoverController: NSViewController {
    private let titleLabel = NSTextField(labelWithString: "")
    private let albumLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let mimeLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")

    public var item: MediaItem? {
        didSet {
            _ = self.view
            if let item = item {
                configure(with: item)
            }
        }
    }

    public override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 160))
        container.wantsLayer = true
        
        let stack = NSStackView(views: [titleLabel, albumLabel, dateLabel, sizeLabel, mimeLabel, durationLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -12)
        ])
        
        titleLabel.font = NSFont.boldSystemFont(ofSize: 13)
        for label in [albumLabel, dateLabel, sizeLabel, mimeLabel, durationLabel] {
            label.font = NSFont.systemFont(ofSize: 11)
            label.textColor = NSColor.secondaryLabelColor
        }
        
        self.view = container
    }

    public func configure(with item: MediaItem) {
        titleLabel.stringValue = item.name
        albumLabel.stringValue = "Album: \(item.bucketName)"
        
        let date = Date(timeIntervalSince1970: Double(item.effectiveDateMs) / 1000.0)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        dateLabel.stringValue = "Date: \(formatter.string(from: date))"
        
        let mb = Double(item.size) / (1024.0 * 1024.0)
        sizeLabel.stringValue = String(format: "Size: %.2f MB", mb)
        mimeLabel.stringValue = "Type: \(item.mime)"
        
        if item.durationMs > 0 {
            let secs = item.durationMs / 1000
            durationLabel.stringValue = String(format: "Duration: %d:%02d", secs / 60, secs % 60)
            durationLabel.isHidden = false
        } else {
            durationLabel.isHidden = true
        }
    }
}
