import Foundation
import AppKit
import UniformTypeIdentifiers


public class AppCoordinator {
    public static let shared = AppCoordinator()

    private var apiClient: PhotoAPIClient?
    private var galleryWindowController: GalleryWindowController?
    private var socketFile: String = ""

    private var socketFD: Int32 = -1
    private let writeLock = NSLock()
    private var devicesByID: [String: ConnectedPhotoDevice] = [:]

    public func run() {
        let env = ProcessInfo.processInfo.environment
        let sockPath = env["TAILCLIP_PLUGIN_SOCK"] ?? ""
        let homeDir = env["TAILCLIP_HOME"] ?? NSHomeDirectory()
        let tokenPath = env["TAILCLIP_TOKEN_PATH"] ?? (homeDir + "/.tailclip_token")

        self.socketFile = sockPath

        NSApplication.shared.setActivationPolicy(.accessory)

        // Initialize API client with default localhost placeholder until device connects
        self.apiClient = PhotoAPIClient(host: "127.0.0.1", port: 8080, tokenPath: tokenPath)

        connectSocket(path: sockPath)

        NSApp.run()
    }

    private func connectSocket(path: String) {
        guard !path.isEmpty else { return }

        DispatchQueue.global().async { [weak self] in
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
            let utf8Path = Array(path.utf8)
            guard utf8Path.count < maxPathLen else {
                close(fd)
                return
            }

            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxPathLen) { cPtr in
                    for i in 0..<utf8Path.count { cPtr[i] = CChar(bitPattern: utf8Path[i]) }
                    cPtr[utf8Path.count] = 0
                }
            }

            let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + utf8Path.count + 1)
            let connectResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                    Darwin.connect(fd, sockAddr, addrLen)
                }
            }

            guard connectResult == 0 else {
                close(fd)
                return
            }

            self?.socketFD = fd

            // Send register
            let registerDict: [String: Any] = [
                "type": "register",
                "plugin_id": "photo-explorer",
                "version": "0.1.0"
            ]
            self?.sendJSONLine(registerDict)

            // Use readFD for fp so socketFD remains valid for thread-safe writes
            let readFD = dup(fd)
            let fp = fdopen(readFD, "r")
            defer {
                if let fp = fp { fclose(fp) }
                close(fd)
                self?.socketFD = -1
            }

            var lineBuffer: UnsafeMutablePointer<CChar>? = nil
            var lineCap: Int = 0
            while let fp = fp, getline(&lineBuffer, &lineCap, fp) > 0 {
                if let lineBuffer = lineBuffer {
                    let line = String(cString: lineBuffer)
                    self?.handleIPCMessage(line)
                }
            }
            if let lineBuffer = lineBuffer {
                free(lineBuffer)
            }
        }
    }

    private func sendJSONLine(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        var payload = data
        payload.append(0x0A)

        writeLock.lock()
        defer { writeLock.unlock() }

        let fd = socketFD
        guard fd >= 0 else { return }

        var total = 0
        let count = payload.count
        while total < count {
            let written = payload.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: total), count - total, 0)
            }
            if written < 0 {
                if errno == EINTR { continue }
                break
            }
            if written == 0 {
                break
            }
            total += written
        }
    }

    private func handleIPCMessage(_ jsonStr: String) {
        guard let data = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch type {
            case "device_connected", "device_updated":
                if let device = json["device"] as? [String: Any],
                   let deviceId = device["id"] as? String {
                    let name = (device["name"] as? String) ?? "Android"
                    if let photoServer = device["photo_server"] as? [String: Any],
                       let host = photoServer["host"] as? String,
                       let port = photoServer["port"] as? Int {
                        let accessMode = (photoServer["access_mode"] as? String) ?? "full"
                        let connectedDevice = ConnectedPhotoDevice(id: deviceId, name: name, host: host, port: port, accessMode: accessMode)
                        self.devicesByID[deviceId] = connectedDevice
                        
                        let tokenPath = ProcessInfo.processInfo.environment["TAILCLIP_TOKEN_PATH"] ?? ""
                        self.apiClient?.updateConnection(host: host, port: port, tokenPath: tokenPath)
                    } else {
                        self.devicesByID.removeValue(forKey: deviceId)
                    }
                    let sortedDevices = Array(self.devicesByID.values).sorted { $0.name < $1.name }
                    self.galleryWindowController?.updateDevices(sortedDevices, selectDeviceId: nil)
                }
            case "device_disconnected":
                if let deviceId = json["device_id"] as? String {
                    self.devicesByID.removeValue(forKey: deviceId)
                    let sortedDevices = Array(self.devicesByID.values).sorted { $0.name < $1.name }
                    self.galleryWindowController?.updateDevices(sortedDevices, selectDeviceId: nil)
                }
            case "invoke_action":
                if let actionId = json["action_id"] as? String {
                    let requestId: String
                    if let strId = json["request_id"] as? String {
                        requestId = strId
                    } else if let intId = json["request_id"] as? Int {
                        requestId = "\(intId)"
                    } else {
                        requestId = UUID().uuidString
                    }
                    self.handleAction(actionId: actionId, requestId: requestId, payload: json)
                }
            case "open_photos", "open_window":
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                
                if galleryWindowController == nil {
                    galleryWindowController = GalleryWindowController(apiClient: apiClient)
                    galleryWindowController?.onWindowClosed = { [weak self] in
                        self?.galleryWindowController = nil
                    }
                }
                
                let sortedDevices = Array(self.devicesByID.values).sorted { $0.name < $1.name }
                let selectDeviceId = json["device_id"] as? String
                galleryWindowController?.updateDevices(sortedDevices, selectDeviceId: selectDeviceId)
                galleryWindowController?.showWindow(nil)
            case "shutdown":
                NSApp.terminate(nil)
            default:
                break
            }
        }
    }

    private func handleAction(actionId: String, requestId: String, payload: [String: Any]) {
        var deviceId = "default"
        if let devID = payload["device_id"] as? String {
            deviceId = devID
        }

        switch actionId {
        case "open_photos", "open_window":
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            
            if galleryWindowController == nil {
                galleryWindowController = GalleryWindowController(apiClient: apiClient)
                galleryWindowController?.onWindowClosed = { [weak self] in
                    self?.galleryWindowController = nil
                }
            }
            let sortedDevices = Array(devicesByID.values).sorted { $0.name < $1.name }
            galleryWindowController?.updateDevices(sortedDevices, selectDeviceId: deviceId)
            galleryWindowController?.showWindow(nil)
            sendActionResult(requestId: requestId, ok: true, error: nil)
        case "clear_cache":
            PhotoCacheManager.shared.clearAllDiskCache()
            sendActionResult(requestId: requestId, ok: true, error: nil)
        default:
            sendActionResult(requestId: requestId, ok: false, error: "Unknown action")
        }
    }

    private func sendActionResult(requestId: String, ok: Bool, error: String?) {
        var dict: [String: Any] = [
            "type": "action_result",
            "request_id": requestId,
            "ok": ok
        ]
        if let error = error {
            dict["error"] = error
        }
        sendJSONLine(dict)
    }
}
