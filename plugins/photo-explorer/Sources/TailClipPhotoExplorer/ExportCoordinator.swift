import Foundation
import AppKit
import AVKit
import UniformTypeIdentifiers

private class FilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let item: MediaItem
    let apiClient: PhotoAPIClient
    private let operationQueue = OperationQueue()

    init(item: MediaItem, apiClient: PhotoAPIClient) {
        self.item = item
        self.apiClient = apiClient
        super.init()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        return item.filename
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        return operationQueue
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let mediaURL = apiClient.mediaURL(id: item.id) else {
            completionHandler(NSError(domain: "ExportCoordinator", code: 404, userInfo: [NSLocalizedDescriptionKey: "Invalid media URL"]))
            return
        }

        var request = URLRequest(url: mediaURL)
        let tokenPath = ProcessInfo.processInfo.environment["TAILCLIP_TOKEN_PATH"] ?? ""
        let token = (try? String(contentsOfFile: tokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let task = URLSession.shared.downloadTask(with: request) { tempURL, response, error in
            if let error = error {
                completionHandler(error)
                return
            }
            guard let tempURL = tempURL else {
                completionHandler(NSError(domain: "ExportCoordinator", code: 500, userInfo: [NSLocalizedDescriptionKey: "No data downloaded"]))
                return
            }

            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                try FileManager.default.moveItem(at: tempURL, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
        task.resume()
    }
}

private final class RetainedFilePromiseProvider: NSFilePromiseProvider {
    var strongDelegate: FilePromiseDelegate?
}

public class ExportCoordinator {
    public static let shared = ExportCoordinator()

    public func copyToPasteboard(item: MediaItem, apiClient: PhotoAPIClient) {
        copyToPasteboard(items: [item], apiClient: apiClient)
    }

    public func copyToPasteboard(items: [MediaItem], apiClient: PhotoAPIClient) {
        guard !items.isEmpty else { return }

        let tokenPath = ProcessInfo.processInfo.environment["TAILCLIP_TOKEN_PATH"] ?? ""
        let token = (try? String(contentsOfFile: tokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // If single photo and non-video, try downloading and writing NSImage
        if items.count == 1, let item = items.first, !item.isVideo, let mediaURL = apiClient.mediaURL(id: item.id) {
            var request = URLRequest(url: mediaURL)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let semaphore = DispatchSemaphore(value: 0)
            var downloadedImage: NSImage?

            URLSession.shared.dataTask(with: request) { data, _, _ in
                defer { semaphore.signal() }
                if let data = data, let image = NSImage(data: data) {
                    downloadedImage = image
                }
            }.resume()

            _ = semaphore.wait(timeout: .now() + 10.0)

            DispatchQueue.main.async {
                let pb = NSPasteboard.general
                pb.clearContents()
                if let image = downloadedImage {
                    pb.writeObjects([image])
                } else {
                    // Fallback to file URL
                    if let url = apiClient.mediaURL(id: item.id) {
                        pb.writeObjects([url as NSURL])
                    }
                }
            }
            return
        }

        // For multiple items or videos, save to temp dir and write file URLs
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tailclip-photo-copy", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let group = DispatchGroup()
        var fileURLs: [NSURL] = []
        let queue = DispatchQueue(label: "com.tailclip.export.copy", attributes: .concurrent)

        for item in items {
            guard let mediaURL = apiClient.mediaURL(id: item.id) else { continue }
            group.enter()

            var request = URLRequest(url: mediaURL)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            URLSession.shared.downloadTask(with: request) { tempURL, _, error in
                defer { group.leave() }
                guard let tempURL = tempURL, error == nil else { return }

                let destURL = tempDir.appendingPathComponent(item.filename)
                try? FileManager.default.removeItem(at: destURL)
                if (try? FileManager.default.moveItem(at: tempURL, to: destURL)) != nil {
                    queue.sync {
                        fileURLs.append(destURL as NSURL)
                    }
                }
            }.resume()
        }

        group.notify(queue: .main) {
            let pb = NSPasteboard.general
            pb.clearContents()
            if !fileURLs.isEmpty {
                pb.writeObjects(fileURLs)
            }
        }
    }

    public func makeFilePromiseProvider(for item: MediaItem, apiClient: PhotoAPIClient) -> NSFilePromiseProvider {
        let type = UTType(mimeType: item.mime) ?? (item.isVideo ? .movie : .image)
        let del = FilePromiseDelegate(item: item, apiClient: apiClient)
        let provider = RetainedFilePromiseProvider(fileType: type.identifier, delegate: del)
        provider.strongDelegate = del
        return provider
    }

    public func saveToDownloads(items: [MediaItem], apiClient: PhotoAPIClient, downloadsPath: String) {
        let downloadsURL = URL(fileURLWithPath: downloadsPath, isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: downloadsURL, withIntermediateDirectories: true)

        let tokenPath = ProcessInfo.processInfo.environment["TAILCLIP_TOKEN_PATH"] ?? ""
        let token = (try? String(contentsOfFile: tokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        for item in items {
            guard let url = apiClient.mediaURL(id: item.id) else { continue }
            
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            URLSession.shared.downloadTask(with: request) { tempURL, _, error in
                guard let tempURL = tempURL, error == nil else { return }
                
                var filename = item.filename
                if filename.isEmpty {
                    filename = "media_\(item.id)"
                }
                var destURL = downloadsURL.appendingPathComponent(filename)
                var counter = 1
                while fm.fileExists(atPath: destURL.path) {
                    let ext = destURL.pathExtension
                    let base = destURL.deletingPathExtension().lastPathComponent
                    if ext.isEmpty {
                        destURL = downloadsURL.appendingPathComponent("\(base)_\(counter)")
                    } else {
                        destURL = downloadsURL.appendingPathComponent("\(base)_\(counter).\(ext)")
                    }
                    counter += 1
                }
                
                _ = try? fm.moveItem(at: tempURL, to: destURL)
            }.resume()
        }
    }
}
