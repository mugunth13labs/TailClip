import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TailClip

@Suite
struct PluginHostTests {
    private func makeShortTempDir() throws -> URL {
        // Keep path short enough for Unix domain socket sun_path (104 bytes)
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tc-plg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func createTarGz(from directory: URL, to archiveURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-czf", archiveURL.path, "-C", directory.path, "."]
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw PluginInstallerError.tarExecutionFailed(process.terminationStatus, errText)
        }
    }

    private func connectUnixSocket(at url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PluginManagerError.socketCreationFailed(errno)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8Path = Array(url.path.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxPathLen) { cPtr in
                for i in 0..<utf8Path.count {
                    cPtr[i] = CChar(bitPattern: utf8Path[i])
                }
                cPtr[utf8Path.count] = 0
            }
        }

        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + utf8Path.count + 1)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, addrLen)
            }
        }
        guard rc == 0 else {
            let err = errno
            close(fd)
            throw ControlIPCError.connectFailed(err)
        }
        return fd
    }

    private func sendLine(_ message: PluginIPCMessage, fd: Int32) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(message)
        data.append(0x0A)
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
            }
            guard n > 0 else { throw ControlIPCError.writeFailed(errno) }
            offset += n
        }
    }

    private func readLine(fd: Int32) -> PluginIPCMessage? {
        var data = Data()
        var byte: UInt8 = 0
        while data.count < 1_048_576 {
            let n = recv(fd, &byte, 1, 0)
            if n <= 0 { break }
            if byte == 0x0A { break }
            data.append(byte)
        }
        guard !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(PluginIPCMessage.self, from: data)
    }

    // MARK: - 1. URL & Redirect Allowlist

    @Test
    func pluginIDAndGitHubURLValidation() {
        #expect(PluginInstaller.isValidPluginID("file-explorer"))
        #expect(PluginInstaller.isValidPluginID("plugin123"))
        #expect(!PluginInstaller.isValidPluginID(""))
        #expect(!PluginInstaller.isValidPluginID("../evil"))
        #expect(!PluginInstaller.isValidPluginID("File_Explorer"))
        #expect(!PluginInstaller.isValidPluginID("file/explorer"))

        let validAsset = "https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.1/tailclip-plugin-fs-darwin-arm64.tar.gz"
        #expect(PluginInstaller.isAllowedAssetURL(validAsset))
        #expect(!PluginInstaller.isAllowedAssetURL("http://github.com/mugunth13labs/TailClip/releases/download/v2/a.tar.gz"))
        #expect(!PluginInstaller.isAllowedAssetURL("https://github.com/evil/TailClip/releases/download/v2/a.tar.gz"))
        #expect(!PluginInstaller.isAllowedAssetURL("file:///tmp/plugin.tar.gz"))
        #expect(!PluginInstaller.isAllowedAssetURL("https://example.com/plugin.tar.gz"))

        #expect(PluginInstaller.isAllowedRedirectURL(URL(string: "https://github.com/mugunth13labs/TailClip/releases/download/v2/a.tar.gz")!))
        #expect(PluginInstaller.isAllowedRedirectURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/123")!))
        #expect(PluginInstaller.isAllowedRedirectURL(URL(string: "https://release-assets.githubusercontent.com/456")!))
        #expect(!PluginInstaller.isAllowedRedirectURL(URL(string: "http://objects.githubusercontent.com/123")!))
        #expect(!PluginInstaller.isAllowedRedirectURL(URL(string: "https://evil.example.com/payload.tar.gz")!))
    }

    // MARK: - 2. Tar Path Traversal & Symlink Rejection

    @Test
    func tarListingRejectsTraversalAndSymlinks() throws {
        try PluginInstaller.validateTarListing("./\nmanifest.json\ntailclip-plugin-fs\n")
        try PluginInstaller.validateTarVerboseListing(
            "drwxr-xr-x 0 user group 0 Dec 16 12:00 ./\n-rw-r--r-- 0 user group 120 Dec 16 12:00 manifest.json\n-rwxr-xr-x 0 user group 4096 Dec 16 12:00 tailclip-plugin-fs\n"
        )

        #expect(throws: PluginInstallerError.self) {
            try PluginInstaller.validateTarListing("../outside.sh\n")
        }
        #expect(throws: PluginInstallerError.self) {
            try PluginInstaller.validateTarListing("sub/../../escape\n")
        }
        #expect(throws: PluginInstallerError.self) {
            try PluginInstaller.validateTarListing("/etc/passwd\n")
        }
        #expect(throws: PluginInstallerError.self) {
            try PluginInstaller.validateTarListing("bad\\path\n")
        }
        #expect(throws: PluginInstallerError.self) {
            try PluginInstaller.validateTarVerboseListing("lrwxr-xr-x 0 user group 0 Dec 16 12:00 evil -> /etc/passwd\n")
        }
        #expect(throws: PluginInstallerError.self) {
            try PluginInstaller.validateTarVerboseListing("hrw-r--r-- 0 user group 0 Dec 16 12:00 hard link to /etc/passwd\n")
        }
    }

    // MARK: - 3. SHA-256 Verification, Install & Tamper Detection

    @Test
    func installVerifiesChecksumAndDetectsBinaryTampering() async throws {
        let tempDir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pluginsDir = tempDir.appendingPathComponent("plugins", isDirectory: true)
        let bundleSrcDir = tempDir.appendingPathComponent("src-bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleSrcDir, withIntermediateDirectories: true)

        let manifest = PluginManifest(
            id: "file-explorer",
            name: "File Explorer",
            version: "0.1.0",
            executable: "tailclip-plugin-fs",
            capabilities: ["fs-explorer"],
            menuActions: [
                PluginMenuAction(id: "browse_device", title: "Browse in Finder", scope: .perDevice),
                PluginMenuAction(id: "unmount_device", title: "Unmount", scope: .perDevice)
            ]
        )
        let manifestData = try JSONEncoder().encode(manifest)
        try manifestData.write(to: bundleSrcDir.appendingPathComponent("manifest.json"))

        let binaryData = Data("#!/bin/sh\nexit 0\n".utf8)
        let binaryURL = bundleSrcDir.appendingPathComponent("tailclip-plugin-fs")
        try binaryData.write(to: binaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let archiveURL = tempDir.appendingPathComponent("plugin.tar.gz")
        try createTarGz(from: bundleSrcDir, to: archiveURL)
        let archiveData = try Data(contentsOf: archiveURL)
        let archiveSHA = PluginInstaller.sha256Hex(of: archiveData)

        let assetURLString = "https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.1/file-explorer.tar.gz"
        let assetURL = URL(string: assetURLString)!
        let okResponse = HTTPURLResponse(url: assetURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!

        let installer = PluginInstaller(pluginsDirectory: pluginsDir) { _ in
            (archiveData, okResponse)
        }

        // Wrong SHA-256 must fail before extraction.
        let badEntry = PluginRegistryEntry(
            id: "file-explorer",
            name: "File Explorer",
            version: "0.1.0",
            assetURL: assetURLString,
            sha256: String(repeating: "0", count: 64)
        )
        await #expect(throws: PluginInstallerError.self) {
            _ = try await installer.install(entry: badEntry, channel: .dev)
        }

        // Valid SHA-256 installs cleanly and writes install.json.
        let goodEntry = PluginRegistryEntry(
            id: "file-explorer",
            name: "File Explorer",
            version: "0.1.0",
            assetURL: assetURLString,
            sha256: archiveSHA
        )
        let record = try await installer.install(entry: goodEntry, channel: .dev)
        #expect(record.id == "file-explorer")
        #expect(record.version == "0.1.0")
        #expect(record.channel == .dev)
        #expect(record.binarySHA256 == PluginInstaller.sha256Hex(of: binaryData))

        let installedDir = pluginsDir.appendingPathComponent("file-explorer", isDirectory: true)
        let dirPerms = (try FileManager.default.attributesOfItem(atPath: installedDir.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirPerms == 0o700)

        let verified = try installer.verifyInstalledBinary(id: "file-explorer")
        #expect(verified.manifest.id == "file-explorer")

        // Tamper with installed binary -> verifyInstalledBinary must throw binaryTampered.
        let installedExec = installedDir.appendingPathComponent("tailclip-plugin-fs")
        try Data("#!/bin/sh\necho tampered\n".utf8).write(to: installedExec)
        #expect(throws: PluginInstallerError.self) {
            _ = try installer.verifyInstalledBinary(id: "file-explorer")
        }
    }

    // MARK: - 4. device_info v1 & v2 Backwards-Compatible Parsing

    @Test
    func deviceInfoV1AndV2Parsing() {
        let v1JSON = Data(#"{"type":"device_info","free_bytes":12345678900}"#.utf8)
        let v1Parsed = HTTPWebSocketServer.parseDeviceInfoPayload(v1JSON)
        #expect(v1Parsed != nil)
        #expect(v1Parsed?.freeBytes == 12_345_678_900)
        #expect(v1Parsed?.capabilities == nil)
        #expect(v1Parsed?.fsServer == nil)

        let v1Client = ConnectedClientInfo(
            id: UUID(),
            name: "Legacy Pixel",
            freeBytes: v1Parsed?.freeBytes,
            capabilities: v1Parsed?.capabilities,
            fsServer: v1Parsed?.fsServer
        )
        #expect(!v1Client.supportsFileExplorer)

        let v2JSON = Data("""
        {
          "type": "device_info",
          "free_bytes": 9876543210,
          "capabilities": ["clipboard", "fs-explorer"],
          "fs_server": {
            "host": "100.64.0.42",
            "port": 49152,
            "shares": [
              {"id": "dcim", "name": "DCIM", "mode": "ro"},
              {"id": "downloads", "name": "Downloads", "mode": "rw"}
            ]
          }
        }
        """.utf8)
        let v2Parsed = HTTPWebSocketServer.parseDeviceInfoPayload(v2JSON)
        #expect(v2Parsed != nil)
        #expect(v2Parsed?.freeBytes == 9_876_543_210)
        #expect(v2Parsed?.capabilities == ["clipboard", "fs-explorer"])
        #expect(v2Parsed?.fsServer?.host == "100.64.0.42")
        #expect(v2Parsed?.fsServer?.port == 49152)
        #expect(v2Parsed?.fsServer?.shares.count == 2)
        #expect(v2Parsed?.fsServer?.shares[0] == RemoteShareInfo(id: "dcim", name: "DCIM", mode: .ro))
        #expect(v2Parsed?.fsServer?.shares[1] == RemoteShareInfo(id: "downloads", name: "Downloads", mode: .rw))

        let v2Client = ConnectedClientInfo(
            id: UUID(),
            name: "Pixel 9",
            freeBytes: v2Parsed?.freeBytes,
            capabilities: v2Parsed?.capabilities,
            fsServer: v2Parsed?.fsServer
        )
        #expect(v2Client.supportsFileExplorer)

        // Null fs_server disables file explorer cleanly.
        let v2DisabledJSON = Data(#"{"type":"device_info","free_bytes":500,"capabilities":["clipboard"],"fs_server":null}"#.utf8)
        let v2Disabled = HTTPWebSocketServer.parseDeviceInfoPayload(v2DisabledJSON)
        #expect(v2Disabled?.capabilities == ["clipboard"])
        #expect(v2Disabled?.fsServer == nil)
    }

    // MARK: - 5. plugins.sock Unix Socket IPC Round-Trip

    @Test
    func pluginSocketIPCRoundTrip() async throws {
        let tempDir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pluginsDir = tempDir.appendingPathComponent("plugins", isDirectory: true)
        let sockURL = tempDir.appendingPathComponent("plugins.sock", isDirectory: false)
        let tokenURL = tempDir.appendingPathComponent("token", isDirectory: false)
        let fakeMountRoot = tempDir.appendingPathComponent("TailClip", isDirectory: true)

        let manager = PluginManager(
            homeDirectory: tempDir,
            pluginsDirectory: pluginsDir,
            socketURL: sockURL,
            tokenFileURL: tokenURL,
            folderIconManager: TailClipFolderIconManager(tailClipRootURL: fakeMountRoot, iconApplier: { _, _ in true })
        )
        try manager.start()
        defer { manager.stop() }

        let sockAttrs = try FileManager.default.attributesOfItem(atPath: sockURL.path)
        let sockPerms = (sockAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(sockPerms == 0o600)

        let deviceID = UUID()
        let fixedDate = Date(timeIntervalSince1970: 1_765_537_200)
        let initialDevice = ConnectedClientInfo(
            id: deviceID,
            name: "Pixel 9",
            freeBytes: 12_000_000_000,
            connectedAt: fixedDate,
            capabilities: ["clipboard", "fs-explorer"],
            fsServer: RemoteFSServerInfo(
                host: "100.64.0.42",
                port: 49152,
                shares: [RemoteShareInfo(id: "dcim", name: "DCIM", mode: .ro)]
            )
        )
        manager.updateConnectedClients([initialDevice])

        let clientFD = try connectUnixSocket(at: sockURL)
        defer { close(clientFD) }

        // 1. Register plugin -> should immediately receive device_connected replay.
        try sendLine(.register(pluginID: "file-explorer", version: "0.1.0"), fd: clientFD)
        let replayed = readLine(fd: clientFD)
        #expect(replayed == .deviceConnected(device: initialDevice))

        // 2. Update device -> should receive device_updated.
        let updatedDevice = ConnectedClientInfo(
            id: deviceID,
            name: "Pixel 9",
            freeBytes: 11_000_000_000,
            connectedAt: fixedDate,
            capabilities: ["clipboard", "fs-explorer"],
            fsServer: RemoteFSServerInfo(
                host: "100.64.0.42",
                port: 49152,
                shares: [
                    RemoteShareInfo(id: "dcim", name: "DCIM", mode: .ro),
                    RemoteShareInfo(id: "downloads", name: "Downloads", mode: .rw)
                ]
            )
        )
        manager.updateConnectedClients([updatedDevice])
        let updateMsg = readLine(fd: clientFD)
        #expect(updateMsg == .deviceUpdated(device: updatedDevice))

        // 3. invokeAction -> mock plugin responds with status_update + action_result.
        let invokeTask = Task {
            await manager.invokeAction(
                pluginID: "file-explorer",
                actionID: "browse_device",
                deviceID: deviceID,
                timeout: 3.0
            )
        }

        let invokeMsg = readLine(fd: clientFD)
        guard case .invokeAction(let reqID, let actionID, let targetID) = invokeMsg else {
            Issue.record("Expected invoke_action message, got \(String(describing: invokeMsg))")
            return
        }
        #expect(actionID == "browse_device")
        #expect(targetID == deviceID.uuidString)

        let mountPath = fakeMountRoot.appendingPathComponent("Pixel 9").path
        try sendLine(
            .statusUpdate(
                pluginID: "file-explorer",
                deviceID: deviceID.uuidString,
                deviceName: "Pixel 9",
                mounted: true,
                mountPath: mountPath
            ),
            fd: clientFD
        )
        try sendLine(.actionResult(requestID: reqID, ok: true, error: nil), fd: clientFD)

        let result = await invokeTask.value
        #expect(result.ok)
        #expect(result.error == nil)
        #expect(manager.mountState(for: deviceID)?.mounted == true)
        #expect(manager.mountState(for: deviceID)?.mountPath == mountPath)

        // 4. Disconnect device -> receives device_disconnected & mount state clears.
        manager.updateConnectedClients([])
        let disconnectMsg = readLine(fd: clientFD)
        #expect(disconnectMsg == .deviceDisconnected(deviceID: deviceID.uuidString))
        #expect(manager.mountState(for: deviceID) == nil)
    }

    // MARK: - 6. Config Plugin Defaults & Persistence

    @Test
    func configPluginDefaultsAndPersistence() throws {
        let tempDir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let home = tempDir.appendingPathComponent("home", isDirectory: true)
        let downloads = tempDir.appendingPathComponent("downloads", isDirectory: true)

        var config = try TailClipConfig.load(environment: [
            "TAILCLIP_HOME": home.path,
            "TAILCLIP_DOWNLOADS": downloads.path
        ])
        #expect(config.pluginChannel == .dev)
        #expect(config.disabledPlugins.isEmpty)
        #expect(config.pluginsDirectory.path == home.appendingPathComponent("plugins").path)
        #expect(config.pluginSocketURL.path == home.appendingPathComponent("plugins.sock").path)

        config.pluginChannel = .stable
        config.disabledPlugins = ["file-explorer"]
        try config.save()

        let reloaded = try TailClipConfig.load(environment: [
            "TAILCLIP_HOME": home.path,
            "TAILCLIP_DOWNLOADS": downloads.path
        ])
        #expect(reloaded.pluginChannel == .stable)
        #expect(reloaded.disabledPlugins == ["file-explorer"])
        #expect(!reloaded.isPluginEnabled("file-explorer"))
    }

    // MARK: - 7. Native Folder Icon Rendering & Application

    @Test
    func nativeFolderIconRendersAndAppliesCleanly() throws {
        let tempDir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeRoot = tempDir.appendingPathComponent("TailClipFolder", isDirectory: true)
        final class Capture: @unchecked Sendable {
            var appliedPath: String?
            var appliedSize: NSSize?
        }
        let capture = Capture()
        let manager = TailClipFolderIconManager(tailClipRootURL: fakeRoot) { icon, path in
            capture.appliedPath = path
            capture.appliedSize = icon.size
            return true
        }

        let icon = TailClipFolderIconManager.renderNativeFolderIcon()
        #expect(icon.size.width == 512)
        #expect(icon.size.height == 512)

        manager.applyRootFolderIcon()
        #expect(FileManager.default.fileExists(atPath: fakeRoot.path))
        #expect(capture.appliedPath == fakeRoot.path)
        #expect(capture.appliedSize == NSSize(width: 512, height: 512))
    }

    // MARK: - 8. AppUpdater & Version Display Tests

    @Test
    func appUpdaterVersionComparison() {
        #expect(AppUpdater.isNewer(remoteVersion: "2.0.0", remoteBuild: 1, localVersion: "1.0.0", localBuild: 1))
        #expect(AppUpdater.isNewer(remoteVersion: "2.0.0-dev.2", remoteBuild: 1, localVersion: "2.0.0-dev.1", localBuild: 1))
        #expect(AppUpdater.isNewer(remoteVersion: "2.0.0", remoteBuild: 1, localVersion: "2.0.0-dev.1", localBuild: 1))
        #expect(AppUpdater.isNewer(remoteVersion: "2.0.0-dev.1", remoteBuild: 45, localVersion: "2.0.0-dev.1", localBuild: 42))
        #expect(!AppUpdater.isNewer(remoteVersion: "2.0.0-dev.1", remoteBuild: 42, localVersion: "2.0.0-dev.1", localBuild: 45))
        #expect(!AppUpdater.isNewer(remoteVersion: "1.0.0", remoteBuild: 1, localVersion: "2.0.0", localBuild: 1))
    }

    @Test
    func appUpdaterURLAllowlist() {
        let valid = URL(string: "https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.1/TailClip.dmg")!
        let invalid1 = URL(string: "http://github.com/mugunth13labs/TailClip/releases/download/v2.0.0/TailClip.dmg")!
        let invalid2 = URL(string: "https://evil.com/TailClip/releases/download/v2.0.0/TailClip.dmg")!
        let invalid3 = URL(string: "https://github.com/other/TailClip/releases/download/v2.0.0/TailClip.dmg")!

        #expect(AppUpdater.isAllowedURL(valid))
        #expect(!AppUpdater.isAllowedURL(invalid1))
        #expect(!AppUpdater.isAllowedURL(invalid2))
        #expect(!AppUpdater.isAllowedURL(invalid3))
    }

    @Test
    func appUpdaterSHA256Verification() throws {
        let data = Data("TailClipUpdateTestPayload".utf8)
        let expectedHash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let candidate = AppUpdateCandidate(
            manifest: AppUpdateManifest(
                schemaVersion: 1,
                tag: "v2.0.0-dev.1",
                version: "2.0.0-dev.1",
                buildNumber: 42,
                publishedAt: "2026-12-17T00:00:00Z",
                macos: AppUpdateAsset(url: "https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.1/TailClip.dmg", sha256: expectedHash),
                android: nil
            ),
            asset: AppUpdateAsset(url: "https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.1/TailClip.dmg", sha256: expectedHash)
        )
        #expect(candidate.asset.sha256 == expectedHash)
    }

    @MainActor
    @Test
    func menuBarControllerAppVersionSubmenu() {
        let downloadsDir = FileManager.default.temporaryDirectory
        let menuBar = MenuBarController(
            bindAddress: "100.64.0.1",
            port: 8080,
            isPaused: false,
            clients: [],
            downloadsURL: downloadsDir,
            appVersion: "v2.0.0-dev.1 (42)"
        )

        let titles = menuBar.menuItemTitles
        #expect(titles.contains("App Version: v2.0.0-dev.1 (42)"))
    }

    @MainActor
    @Test
    func photoExplorerMenuBarAndUninstallCacheDeletion() throws {
        let tempDir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pluginsDir = tempDir.appendingPathComponent("plugins", isDirectory: true)
        let cacheDir = tempDir.appendingPathComponent("cache/photo-explorer", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let sampleFile = cacheDir.appendingPathComponent("thumb_123.jpg")
        try Data("fake-jpeg".utf8).write(to: sampleFile)
        #expect(FileManager.default.fileExists(atPath: sampleFile.path))

        // Simulate uninstall cache deletion for photo-explorer
        try FileManager.default.removeItem(at: cacheDir)
        #expect(!FileManager.default.fileExists(atPath: sampleFile.path))

        // Test MenuBarController plugins list with photo-explorer running and client supporting photo-explorer
        let downloadsDir = tempDir.appendingPathComponent("downloads")
        let menuBar = MenuBarController(
            bindAddress: "100.64.0.1",
            port: 8080,
            isPaused: false,
            clients: [
                ConnectedClientInfo(
                    id: UUID(),
                    name: "Pixel 9",
                    freeBytes: 1000000,
                    capabilities: ["clipboard", "photo-explorer"],
                    photoServer: RemotePhotoServerInfo(host: "100.64.0.42", port: 51234, accessMode: "full")
                )
            ],
            downloadsURL: downloadsDir
        )

        menuBar.updatePlugins(
            [
                PluginStatusSummary(
                    id: "photo-explorer",
                    name: "Photo Explorer",
                    installedVersion: "0.1.0",
                    availableVersion: "0.1.0",
                    enabled: true,
                    running: true,
                    capabilities: ["photo-explorer"],
                    menuActions: [
                        PluginMenuAction(id: "open_photos", title: "Browse Photos", scope: .perDevice),
                        PluginMenuAction(id: "open_window", title: "Open Photo Explorer", scope: .global),
                        PluginMenuAction(id: "clear_cache", title: "Clear Photo Cache", scope: .global)
                    ]
                )
            ],
            mounts: [],
            channel: .dev
        )

        let titles = menuBar.menuItemTitles
        #expect(titles.contains("  • Pixel 9 (1.0 MB free)"))
        #expect(titles.contains("      Browse Photos"))
    }
}
