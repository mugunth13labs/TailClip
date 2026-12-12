import Foundation
import Testing
@testable import TailClip13

@Suite
struct ConfigTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailclip13-config-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test
    func environmentOverridesAndTokenPermissions() throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let home = tempRoot.appendingPathComponent("home", isDirectory: true)
        let downloads = tempRoot.appendingPathComponent("downloads", isDirectory: true)

        let config = try TailClipConfig.load(environment: [
            "TAILCLIP13_HOME": home.path,
            "TAILCLIP13_DOWNLOADS": downloads.path,
            "TAILCLIP13_BIND": "127.0.0.1",
            "TAILCLIP13_PORT": "0"
        ])

        #expect(config.homeDirectory.path == home.path)
        #expect(config.downloadsDirectory.path == downloads.path)
        #expect(config.bindAddressOverride == "127.0.0.1")
        #expect(config.port == 0)

        let token1 = try config.loadOrCreateToken()
        #expect(token1.count == 64)
        #expect(TailClipConfig.isValidHexToken(token1))

        let tokenAttrs = try FileManager.default.attributesOfItem(atPath: config.tokenFileURL.path)
        let tokenPerms = (tokenAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(tokenPerms == 0o600)

        let homeAttrs = try FileManager.default.attributesOfItem(atPath: config.homeDirectory.path)
        let homePerms = (homeAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(homePerms == 0o700)

        let token2 = try config.loadOrCreateToken()
        #expect(token1 == token2)

        let rotated = try config.rotateToken()
        #expect(rotated.count == 64)
        #expect(rotated != token1)
        #expect(try config.loadOrCreateToken() == rotated)
    }

    @Test
    func saveAndReloadConfig() throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let home = tempRoot.appendingPathComponent("home", isDirectory: true)
        let downloads = tempRoot.appendingPathComponent("downloads", isDirectory: true)

        var config = TailClipConfig(
            homeDirectory: home,
            downloadsDirectory: downloads,
            bindAddressOverride: "127.0.0.1",
            port: 9913,
            hostName: "Test Mac Studio",
            paused: true,
            lastTargetDeviceName: "Pixel 9"
        )
        try config.save()
        config.paused = false

        let reloaded = try TailClipConfig.load(environment: [
            "TAILCLIP13_HOME": home.path,
            "TAILCLIP13_DOWNLOADS": downloads.path
        ])
        #expect(reloaded.paused)
        #expect(reloaded.hostName == "Test Mac Studio")
        #expect(reloaded.lastTargetDeviceName == "Pixel 9")
        #expect(reloaded.bindAddressOverride == "127.0.0.1")
        #expect(reloaded.port == 9913)
    }

    @Test
    func pairingURIAndFilenameSanitization() throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let home = tempRoot.appendingPathComponent("home", isDirectory: true)
        let downloads = tempRoot.appendingPathComponent("downloads", isDirectory: true)

        let config = TailClipConfig(
            homeDirectory: home,
            downloadsDirectory: downloads,
            port: 9913,
            hostName: "Mugunth's MacBook Pro & Dev"
        )
        try config.ensureDirectories()

        let token = String(repeating: "a", count: 64)
        let uriString = config.pairingURI(host: "100.64.0.12", port: 9913, token: token)
        let components = URLComponents(string: uriString)
        #expect(components?.scheme == "tailclip13")
        #expect(components?.host == "pair")
        let items = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["host"] == "100.64.0.12")
        #expect(items["port"] == "9913")
        #expect(items["token"] == token)
        #expect(items["name"] == "Mugunth's MacBook Pro & Dev")

        #expect(TailClipConfig.sanitizeFilename("../../etc/passwd") == "passwd")
        #expect(TailClipConfig.sanitizeFilename("..") == "clip.bin")
        #expect(TailClipConfig.sanitizeFilename("hello\r\n\"world\".txt") == "hello\"world\".txt")
        #expect(TailClipConfig.sanitizeFilename(".gitignore") == ".gitignore")
        #expect(TailClipConfig.sanitizeFilename("Théodore_Géricault_-_The_Raft.jpg") == "Théodore_Géricault_-_The_Raft.jpg")

        let defaultConfig = try TailClipConfig.load(environment: [:])
        let expectedDownloads = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
        #expect(defaultConfig.downloadsDirectory.path == expectedDownloads.path)

        let firstURL = config.uniqueDownloadURL(for: "report.pdf")
        #expect(firstURL.lastPathComponent == "report.pdf")
        try Data("one".utf8).write(to: firstURL)
        let secondURL = config.uniqueDownloadURL(for: "report.pdf")
        #expect(secondURL.lastPathComponent == "report (1).pdf")
        try Data("two".utf8).write(to: secondURL)
        let thirdURL = config.uniqueDownloadURL(for: "report.pdf")
        #expect(thirdURL.lastPathComponent == "report (2).pdf")

        #expect(config.availableDownloadBytes() != nil)
    }
}
