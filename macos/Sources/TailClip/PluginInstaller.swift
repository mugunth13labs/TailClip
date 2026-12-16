import CryptoKit
import Foundation

enum PluginInstallerError: Error, LocalizedError, Equatable {
    case invalidPluginID(String)
    case disallowedURL(String)
    case disallowedRedirect(String)
    case httpError(Int, String)
    case registryAssetNotFound(PluginChannel)
    case pluginNotFoundInRegistry(String)
    case checksumMismatch(expected: String, actual: String)
    case invalidArchiveListing(String)
    case tarExecutionFailed(Int32, String)
    case invalidManifest(String)
    case missingExecutable(String)
    case symlinkNotAllowed(String)
    case notInstalled(String)
    case binaryTampered(id: String, expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .invalidPluginID(let id):
            return "Invalid plugin ID '\(id)' (must match ^[a-z0-9-]+$)"
        case .disallowedURL(let url):
            return "Disallowed plugin URL (GitHub releases only): \(url)"
        case .disallowedRedirect(let url):
            return "Blocked redirect to non-GitHub host: \(url)"
        case .httpError(let code, let url):
            return "HTTP \(code) fetching \(url)"
        case .registryAssetNotFound(let channel):
            return "No plugins-registry.json asset found for channel '\(channel.rawValue)'"
        case .pluginNotFoundInRegistry(let id):
            return "Plugin '\(id)' was not found in the GitHub plugin registry"
        case .checksumMismatch(let expected, let actual):
            return "SHA-256 mismatch (expected \(expected), got \(actual))"
        case .invalidArchiveListing(let detail):
            return "Rejected unsafe plugin archive: \(detail)"
        case .tarExecutionFailed(let code, let stderr):
            return "tar failed with exit code \(code): \(stderr)"
        case .invalidManifest(let detail):
            return "Invalid plugin manifest.json: \(detail)"
        case .missingExecutable(let name):
            return "Plugin executable '\(name)' missing from archive"
        case .symlinkNotAllowed(let path):
            return "Symlink not allowed in plugin bundle: \(path)"
        case .notInstalled(let id):
            return "Plugin '\(id)' is not installed"
        case .binaryTampered(let id, let expected, let actual):
            return "Plugin '\(id)' binary SHA-256 verification failed (expected \(expected), got \(actual))"
        }
    }
}

final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let allowedRedirectHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"
    ]

    static func isAllowedRedirectURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedRedirectHosts.contains(host) else {
            return false
        }
        return true
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let targetURL = request.url, Self.isAllowedRedirectURL(targetURL) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

final class PluginInstaller: @unchecked Sendable {
    typealias DataFetcher = @Sendable (URL) async throws -> (Data, URLResponse)

    static let stableRegistryURL = URL(
        string: "https://github.com/mugunth13labs/TailClip/releases/latest/download/plugins-registry.json"
    )!
    static let devReleasesAPIURL = URL(
        string: "https://api.github.com/repos/mugunth13labs/TailClip/releases?per_page=10"
    )!
    static let requiredAssetURLPrefix = "https://github.com/mugunth13labs/TailClip/releases/download/"

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        let tagName: String
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case draft
            case prerelease
            case assets
        }
    }

    let pluginsDirectory: URL
    private let session: URLSession
    private let redirectDelegate: GitHubRedirectDelegate
    private let dataFetcher: DataFetcher?

    init(
        pluginsDirectory: URL,
        session: URLSession? = nil,
        dataFetcher: DataFetcher? = nil
    ) {
        self.pluginsDirectory = pluginsDirectory
        let delegate = GitHubRedirectDelegate()
        self.redirectDelegate = delegate
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 120
            configuration.httpAdditionalHeaders = [
                "User-Agent": "TailClip-PluginInstaller/2.0",
                "Accept": "application/vnd.github+json"
            ]
            self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        }
        self.dataFetcher = dataFetcher
    }

    // MARK: - Static Validators

    static func isValidPluginID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        for scalar in id.unicodeScalars {
            switch scalar.value {
            case 97...122, 48...57, 45: // a-z, 0-9, '-'
                continue
            default:
                return false
            }
        }
        return true
    }

    static func isAllowedAssetURL(_ urlString: String) -> Bool {
        guard urlString.hasPrefix(requiredAssetURLPrefix),
              let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return false
        }
        return true
    }

    static func isAllowedRedirectURL(_ url: URL) -> Bool {
        GitHubRedirectDelegate.isAllowedRedirectURL(url)
    }

    static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 48...57, 97...102, 65...70:
                continue
            default:
                return false
            }
        }
        return true
    }

    static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func validateTarListing(_ listing: String) throws {
        let lines = listing.split(whereSeparator: \.isNewline).map(String.init)
        guard !lines.isEmpty else {
            throw PluginInstallerError.invalidArchiveListing("archive is empty")
        }
        for rawLine in lines {
            let entry = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            try validateArchiveEntryPath(entry)
        }
    }

    static func validateTarVerboseListing(_ listing: String) throws {
        let lines = listing.split(whereSeparator: \.isNewline).map(String.init)
        guard !lines.isEmpty else {
            throw PluginInstallerError.invalidArchiveListing("archive is empty")
        }
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let firstChar = line.first else { continue }
            if firstChar == "l" || firstChar == "h" {
                throw PluginInstallerError.invalidArchiveListing("symlink or hardlink entry rejected: \(line)")
            }
            if firstChar != "-" && firstChar != "d" {
                throw PluginInstallerError.invalidArchiveListing("unsupported entry type '\(firstChar)': \(line)")
            }
            if line.contains(" -> ") || line.contains(" link to ") {
                throw PluginInstallerError.invalidArchiveListing("link target rejected: \(line)")
            }
        }
    }

    private static func validateArchiveEntryPath(_ path: String) throws {
        if path.hasPrefix("/") {
            throw PluginInstallerError.invalidArchiveListing("absolute path rejected: \(path)")
        }
        if path.contains("\\") || path.contains("\0") {
            throw PluginInstallerError.invalidArchiveListing("illegal path character rejected: \(path)")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component == ".." {
                throw PluginInstallerError.invalidArchiveListing("parent directory traversal rejected: \(path)")
            }
        }
    }

    // MARK: - Registry Fetching

    func fetchRegistry(channel: PluginChannel) async throws -> PluginRegistry {
        let registryURL: URL
        switch channel {
        case .stable:
            registryURL = Self.stableRegistryURL
        case .dev:
            registryURL = try await resolveDevRegistryAssetURL()
        }

        let (data, response) = try await fetchData(from: registryURL)
        try validateHTTPResponse(response, requestedURL: registryURL)
        return try JSONDecoder().decode(PluginRegistry.self, from: data)
    }

    private func resolveDevRegistryAssetURL() async throws -> URL {
        let (data, response) = try await fetchData(from: Self.devReleasesAPIURL)
        try validateHTTPResponse(response, requestedURL: Self.devReleasesAPIURL)

        let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        for release in releases where release.draft != true {
            if let asset = release.assets.first(where: { $0.name == "plugins-registry.json" }) {
                guard Self.isAllowedAssetURL(asset.browserDownloadURL),
                      let assetURL = URL(string: asset.browserDownloadURL) else {
                    throw PluginInstallerError.disallowedURL(asset.browserDownloadURL)
                }
                return assetURL
            }
        }
        throw PluginInstallerError.registryAssetNotFound(.dev)
    }

    // MARK: - Install / Uninstall / Verify

    func install(pluginID: String, channel: PluginChannel) async throws -> InstalledPluginRecord {
        guard Self.isValidPluginID(pluginID) else {
            throw PluginInstallerError.invalidPluginID(pluginID)
        }
        let registry = try await fetchRegistry(channel: channel)
        guard let entry = registry.plugins.first(where: { $0.id == pluginID }) else {
            throw PluginInstallerError.pluginNotFoundInRegistry(pluginID)
        }
        return try await install(entry: entry, channel: channel)
    }

    func install(entry: PluginRegistryEntry, channel: PluginChannel) async throws -> InstalledPluginRecord {
        guard Self.isValidPluginID(entry.id) else {
            throw PluginInstallerError.invalidPluginID(entry.id)
        }
        guard Self.isAllowedAssetURL(entry.assetURL),
              let assetURL = URL(string: entry.assetURL) else {
            throw PluginInstallerError.disallowedURL(entry.assetURL)
        }
        let expectedTarballSHA = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidSHA256Hex(expectedTarballSHA) else {
            throw PluginInstallerError.checksumMismatch(expected: expectedTarballSHA, actual: "<invalid-expected-sha256>")
        }

        let (tarballData, response) = try await fetchData(from: assetURL)
        try validateHTTPResponse(response, requestedURL: assetURL)

        let actualTarballSHA = Self.sha256Hex(of: tarballData)
        guard HTTPWebSocketServer.constantTimeEquals(expectedTarballSHA, actualTarballSHA) else {
            throw PluginInstallerError.checksumMismatch(expected: expectedTarballSHA, actual: actualTarballSHA)
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: pluginsDirectory.path) {
            try fm.createDirectory(
                at: pluginsDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pluginsDirectory.path)

        let stagingDir = pluginsDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let archiveURL = pluginsDirectory.appendingPathComponent(".archive-\(UUID().uuidString).tar.gz", isDirectory: false)
        defer {
            try? fm.removeItem(at: archiveURL)
            if fm.fileExists(atPath: stagingDir.path) {
                try? fm.removeItem(at: stagingDir)
            }
        }

        try tarballData.write(to: archiveURL, options: .atomic)

        // Inspect tar listing (names and verbose modes) before extracting anything.
        let namesListing = try runProcess(executablePath: "/usr/bin/tar", arguments: ["-tzf", archiveURL.path])
        try Self.validateTarListing(namesListing)
        let verboseListing = try runProcess(executablePath: "/usr/bin/tar", arguments: ["-tvzf", archiveURL.path])
        try Self.validateTarVerboseListing(verboseListing)

        try fm.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = try runProcess(
            executablePath: "/usr/bin/tar",
            arguments: ["-xzf", archiveURL.path, "-C", stagingDir.path]
        )

        // Defense in depth: verify extracted tree contains no symlinks.
        try verifyNoSymlinks(in: stagingDir)

        // Validate manifest.json
        let manifestURL = stagingDir.appendingPathComponent("manifest.json", isDirectory: false)
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw PluginInstallerError.invalidManifest("manifest.json missing from archive")
        }
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest: PluginManifest
        do {
            manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)
        } catch {
            throw PluginInstallerError.invalidManifest(error.localizedDescription)
        }

        guard manifest.id == entry.id, Self.isValidPluginID(manifest.id) else {
            throw PluginInstallerError.invalidManifest("manifest id '\(manifest.id)' does not match '\(entry.id)'")
        }
        guard Self.isSafeExecutableFilename(manifest.executable) else {
            throw PluginInstallerError.invalidManifest("unsafe executable name '\(manifest.executable)'")
        }

        let stagedExecURL = stagingDir.appendingPathComponent(manifest.executable, isDirectory: false)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: stagedExecURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw PluginInstallerError.missingExecutable(manifest.executable)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagedExecURL.path)

        let binarySHA256 = try Self.sha256Hex(ofFile: stagedExecURL)
        let record = InstalledPluginRecord(
            id: manifest.id,
            version: manifest.version,
            channel: channel,
            installedAt: Date(),
            assetURL: entry.assetURL,
            binarySHA256: binarySHA256
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let recordData = try encoder.encode(record)
        let installRecordURL = stagingDir.appendingPathComponent("install.json", isDirectory: false)
        try recordData.write(to: installRecordURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: installRecordURL.path)

        // Best-effort clear of com.apple.quarantine before atomic move into place.
        clearQuarantineAttribute(at: stagingDir)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagingDir.path)

        let destinationDir = pluginsDirectory.appendingPathComponent(manifest.id, isDirectory: true)
        if fm.fileExists(atPath: destinationDir.path) {
            _ = try fm.replaceItemAt(destinationDir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: destinationDir)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destinationDir.path)
        clearQuarantineAttribute(at: destinationDir)

        return record
    }

    func uninstall(pluginID: String) throws {
        guard Self.isValidPluginID(pluginID) else {
            throw PluginInstallerError.invalidPluginID(pluginID)
        }
        let dir = pluginsDirectory.appendingPathComponent(pluginID, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else {
            throw PluginInstallerError.notInstalled(pluginID)
        }
        try fm.removeItem(at: dir)
    }

    @discardableResult
    func verifyInstalledBinary(id: String) throws -> (manifest: PluginManifest, record: InstalledPluginRecord, executableURL: URL) {
        guard Self.isValidPluginID(id) else {
            throw PluginInstallerError.invalidPluginID(id)
        }
        let fm = FileManager.default
        let pluginDir = pluginsDirectory.appendingPathComponent(id, isDirectory: true)
        let manifestURL = pluginDir.appendingPathComponent("manifest.json", isDirectory: false)
        let recordURL = pluginDir.appendingPathComponent("install.json", isDirectory: false)

        guard fm.fileExists(atPath: manifestURL.path), fm.fileExists(atPath: recordURL.path) else {
            throw PluginInstallerError.notInstalled(id)
        }

        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.id == id, Self.isSafeExecutableFilename(manifest.executable) else {
            throw PluginInstallerError.invalidManifest("manifest mismatch or unsafe executable for '\(id)'")
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(InstalledPluginRecord.self, from: Data(contentsOf: recordURL))
        guard record.id == id else {
            throw PluginInstallerError.invalidManifest("install.json id mismatch for '\(id)'")
        }

        let executableURL = pluginDir.appendingPathComponent(manifest.executable, isDirectory: false)
        let attrs = try fm.attributesOfItem(atPath: executableURL.path)
        if let fileType = attrs[.type] as? FileAttributeType, fileType == .typeSymbolicLink {
            throw PluginInstallerError.symlinkNotAllowed(executableURL.path)
        }

        let expectedSHA = record.binarySHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let actualSHA = try Self.sha256Hex(ofFile: executableURL)
        guard Self.isValidSHA256Hex(expectedSHA),
              HTTPWebSocketServer.constantTimeEquals(expectedSHA, actualSHA) else {
            throw PluginInstallerError.binaryTampered(id: id, expected: expectedSHA, actual: actualSHA)
        }

        return (manifest: manifest, record: record, executableURL: executableURL)
    }

    func listInstalled() -> [(manifest: PluginManifest, record: InstalledPluginRecord)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var results: [(PluginManifest, InstalledPluginRecord)] = []

        for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = dir.lastPathComponent
            guard Self.isValidPluginID(id) else { continue }
            let manifestURL = dir.appendingPathComponent("manifest.json", isDirectory: false)
            let recordURL = dir.appendingPathComponent("install.json", isDirectory: false)
            guard let manifestData = try? Data(contentsOf: manifestURL),
                  let recordData = try? Data(contentsOf: recordURL),
                  let manifest = try? JSONDecoder().decode(PluginManifest.self, from: manifestData),
                  let record = try? decoder.decode(InstalledPluginRecord.self, from: recordData),
                  manifest.id == id,
                  record.id == id else {
                continue
            }
            results.append((manifest, record))
        }
        return results
    }

    // MARK: - Helpers

    private static func isSafeExecutableFilename(_ name: String) -> Bool {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0"),
              name != ".",
              name != ".." else {
            return false
        }
        return true
    }

    private func fetchData(from url: URL) async throws -> (Data, URLResponse) {
        if let dataFetcher {
            return try await dataFetcher(url)
        }
        var request = URLRequest(url: url)
        request.setValue("TailClip-PluginInstaller/2.0", forHTTPHeaderField: "User-Agent")
        return try await session.data(for: request)
    }

    private func validateHTTPResponse(_ response: URLResponse, requestedURL: URL) throws {
        if let finalURL = response.url {
            let isGitHubAPI = finalURL.scheme?.lowercased() == "https" && finalURL.host?.lowercased() == "api.github.com"
            if !isGitHubAPI && !Self.isAllowedRedirectURL(finalURL) {
                throw PluginInstallerError.disallowedRedirect(finalURL.absoluteString)
            }
        }
        if let httpResponse = response as? HTTPURLResponse {
            guard (200...299).contains(httpResponse.statusCode) else {
                throw PluginInstallerError.httpError(httpResponse.statusCode, requestedURL.absoluteString)
            }
        }
    }

    private func verifyNoSymlinks(in directory: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return
        }
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw PluginInstallerError.symlinkNotAllowed(fileURL.path)
            }
        }
    }

    private func clearQuarantineAttribute(at url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        process.arguments = ["-dr", "com.apple.quarantine", url.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    private func runProcess(executablePath: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            throw PluginInstallerError.tarExecutionFailed(process.terminationStatus, stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return stdout
    }
}
