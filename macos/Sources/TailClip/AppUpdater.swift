import AppKit
import CryptoKit
import Foundation

enum AppUpdaterError: Error, LocalizedError, Equatable {
    case disallowedURL(String)
    case invalidManifest(String)
    case httpError(Int, String)
    case checksumMismatch(expected: String, actual: String)
    case mountFailed(String)
    case swapFailed(String)
    case unsupportedPlatform

    var errorDescription: String? {
        switch self {
        case .disallowedURL(let url):
            return "Disallowed update URL (GitHub releases only): \(url)"
        case .invalidManifest(let detail):
            return "Invalid app-update.json manifest: \(detail)"
        case .httpError(let code, let url):
            return "HTTP \(code) fetching update from \(url)"
        case .checksumMismatch(let expected, let actual):
            return "DMG SHA-256 checksum mismatch (expected \(expected), got \(actual))"
        case .mountFailed(let detail):
            return "Failed to mount DMG: \(detail)"
        case .swapFailed(let detail):
            return "Failed to install update application bundle: \(detail)"
        case .unsupportedPlatform:
            return "Update installation is only supported on macOS"
        }
    }
}

struct AppUpdateAsset: Codable, Equatable, Sendable {
    let url: String
    let sha256: String

    enum CodingKeys: String, CodingKey {
        case url
        case sha256
    }
}

struct AppUpdateManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let tag: String
    let version: String
    let buildNumber: Int
    let publishedAt: String
    let macos: AppUpdateAsset
    let android: AppUpdateAsset?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case tag
        case version
        case buildNumber = "build_number"
        case publishedAt = "published_at"
        case macos
        case android
    }
}

struct AppUpdateCandidate: Equatable, Sendable {
    let manifest: AppUpdateManifest
    let asset: AppUpdateAsset
}

enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case available(AppUpdateCandidate)
    case downloading
    case installing
    case failed(String)
}

struct ParsedVersion: Equatable, Comparable {
    let components: [Int]
    let prerelease: String?
    let isPrerelease: Bool

    init(_ versionString: String) {
        let cleaned = versionString.hasPrefix("v") ? String(versionString.dropFirst()) : versionString
        let parts = cleaned.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true)
        let corePart = String(parts[0])
        self.prerelease = parts.count > 1 ? String(parts[1]) : nil
        self.isPrerelease = self.prerelease != nil
        self.components = corePart.split(separator: ".").compactMap { Int($0) }
    }

    static func < (lhs: ParsedVersion, rhs: ParsedVersion) -> Bool {
        if lhs.components != rhs.components {
            return lhs.components.lexicographicallyPrecedes(rhs.components)
        }
        if lhs.isPrerelease != rhs.isPrerelease {
            return lhs.isPrerelease && !rhs.isPrerelease
        }
        guard let lPre = lhs.prerelease, let rPre = rhs.prerelease else {
            return false
        }
        return lPre.compare(rPre, options: .numeric) == .orderedAscending
    }
}

final class AppUpdater: @unchecked Sendable {
    typealias DataFetcher = @Sendable (URL) async throws -> (Data, URLResponse)

    static let stableManifestURL = URL(
        string: "https://github.com/mugunth13labs/TailClip/releases/latest/download/app-update.json"
    )!
    static let devReleasesAPIURL = URL(
        string: "https://api.github.com/repos/mugunth13labs/TailClip/releases?per_page=10"
    )!
    static let requiredAssetURLPrefix = "https://github.com/mugunth13labs/TailClip/releases/"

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

    static func isAllowedURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              GitHubRedirectDelegate.allowedRedirectHosts.contains(host) else {
            return false
        }
        let absoluteString = url.absoluteString
        return absoluteString.hasPrefix("https://github.com/mugunth13labs/TailClip/releases/")
    }

    static func isNewer(remoteVersion: String, remoteBuild: Int, localVersion: String, localBuild: Int) -> Bool {
        let remotePV = ParsedVersion(remoteVersion)
        let localPV = ParsedVersion(localVersion)
        if remotePV > localPV {
            return true
        }
        if remotePV == localPV {
            return remoteBuild > localBuild
        }
        return false
    }

    static func formattedAppVersion(bundle: Bundle = .main) -> String {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "v\(short) (\(build))"
    }

    private let session: URLSession
    private let dataFetcher: DataFetcher?

    init(session: URLSession? = nil, dataFetcher: DataFetcher? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 120
            configuration.httpAdditionalHeaders = [
                "User-Agent": "TailClip-AppUpdater/2.0",
                "Accept": "application/vnd.github+json"
            ]
            let delegate = GitHubRedirectDelegate()
            self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        }
        self.dataFetcher = dataFetcher
    }

    func checkForUpdate(channel: PluginChannel) async throws -> AppUpdateCandidate? {
        let manifest: AppUpdateManifest
        if channel == .stable {
            manifest = try await fetchManifest(from: Self.stableManifestURL)
        } else {
            manifest = try await fetchDevManifest()
        }

        let localVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let localBuildStr = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        let localBuild = Int(localBuildStr) ?? 1

        if Self.isNewer(remoteVersion: manifest.version, remoteBuild: manifest.buildNumber, localVersion: localVersion, localBuild: localBuild) {
            guard Self.isAllowedURL(URL(string: manifest.macos.url)!) else {
                throw AppUpdaterError.disallowedURL(manifest.macos.url)
            }
            return AppUpdateCandidate(manifest: manifest, asset: manifest.macos)
        }
        return nil
    }

    private func fetchManifest(from url: URL) async throws -> AppUpdateManifest {
        guard Self.isAllowedURL(url) else {
            throw AppUpdaterError.disallowedURL(url.absoluteString)
        }
        let data: Data
        if let dataFetcher {
            let (d, _) = try await dataFetcher(url)
            data = d
        } else {
            let (d, resp) = try await session.data(from: url)
            guard let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
                throw AppUpdaterError.httpError(code, url.absoluteString)
            }
            data = d
        }
        do {
            return try JSONDecoder().decode(AppUpdateManifest.self, from: data)
        } catch {
            throw AppUpdaterError.invalidManifest(error.localizedDescription)
        }
    }

    private func fetchDevManifest() async throws -> AppUpdateManifest {
        let url = Self.devReleasesAPIURL
        let data: Data
        if let dataFetcher {
            let (d, _) = try await dataFetcher(url)
            data = d
        } else {
            let (d, resp) = try await session.data(from: url)
            guard let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
                throw AppUpdaterError.httpError(code, url.absoluteString)
            }
            data = d
        }

        let releases: [GitHubRelease]
        do {
            releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        } catch {
            throw AppUpdaterError.invalidManifest("Failed to parse GitHub releases API: \(error.localizedDescription)")
        }

        for release in releases {
            if release.draft == true { continue }
            if let updateAssetInfo = release.assets.first(where: { $0.name == "app-update.json" }) {
                guard let assetURL = URL(string: updateAssetInfo.browserDownloadURL), Self.isAllowedURL(assetURL) else {
                    continue
                }
                do {
                    return try await fetchManifest(from: assetURL)
                } catch {
                    continue
                }
            }
        }
        throw AppUpdaterError.invalidManifest("No valid app-update.json found in recent GitHub releases")
    }

    func downloadAndInstall(candidate: AppUpdateCandidate, beforeExit: @escaping @Sendable () -> Void) async throws {
        guard let assetURL = URL(string: candidate.asset.url), Self.isAllowedURL(assetURL) else {
            throw AppUpdaterError.disallowedURL(candidate.asset.url)
        }

        let data: Data
        if let dataFetcher {
            let (d, _) = try await dataFetcher(assetURL)
            data = d
        } else {
            let (d, resp) = try await session.data(from: assetURL)
            guard let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
                throw AppUpdaterError.httpError(code, assetURL.absoluteString)
            }
            data = d
        }

        // Verify SHA-256
        let computedHash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard computedHash.lowercased() == candidate.asset.sha256.lowercased() else {
            throw AppUpdaterError.checksumMismatch(expected: candidate.asset.sha256, actual: computedHash)
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let dmgURL = tmpDir.appendingPathComponent("TailClip.dmg")
        try data.write(to: dmgURL)

        let mountPoint = tmpDir.appendingPathComponent("mnt", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let attachProcess = Process()
        attachProcess.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        attachProcess.arguments = ["attach", "-nobrowse", "-quiet", "-mountpoint", mountPoint.path, dmgURL.path]
        try attachProcess.run()
        attachProcess.waitUntilExit()
        guard attachProcess.terminationStatus == 0 else {
            throw AppUpdaterError.mountFailed("hdiutil attach exited with status \(attachProcess.terminationStatus)")
        }

        let mountedAppURL = mountPoint.appendingPathComponent("TailClip.app", isDirectory: true)
        let stageAppURL = tmpDir.appendingPathComponent("TailClip.app", isDirectory: true)
        if FileManager.default.fileExists(atPath: stageAppURL.path) {
            try FileManager.default.removeItem(at: stageAppURL)
        }
        try FileManager.default.copyItem(at: mountedAppURL, to: stageAppURL)

        let detachProcess = Process()
        detachProcess.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        detachProcess.arguments = ["detach", "-quiet", mountPoint.path]
        try detachProcess.run()
        detachProcess.waitUntilExit()

        let xattrProcess = Process()
        xattrProcess.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattrProcess.arguments = ["-cr", stageAppURL.path]
        try xattrProcess.run()
        xattrProcess.waitUntilExit()

        let mainBundleURL = Bundle.main.bundleURL
        let targetAppURL: URL
        if mainBundleURL.pathExtension == "app" {
            targetAppURL = mainBundleURL
        } else {
            targetAppURL = URL(fileURLWithPath: "/Applications/TailClip.app")
        }

        beforeExit()

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let scriptContent = """
        #!/bin/sh
        while kill -0 \(currentPID) 2>/dev/null; do
            sleep 0.1
        done

        TARGET="\(targetAppURL.path)"
        STAGED="\(stageAppURL.path)"
        BAK="${TARGET}.bak"

        if rm -rf "$BAK" 2>/dev/null && mv "$TARGET" "$BAK" 2>/dev/null && mv "$STAGED" "$TARGET" 2>/dev/null; then
            rm -rf "$BAK"
        else
            osascript -e "do shell script \\"rm -rf '$BAK' && mv '$TARGET' '$BAK' && mv '$STAGED' '$TARGET' && rm -rf '$BAK'\\" with administrator privileges" || {
                if [ -d "$BAK" ]; then
                    rm -rf "$TARGET" 2>/dev/null
                    mv "$BAK" "$TARGET"
                fi
                exit 1
            }
        fi

        /usr/bin/xattr -cr "$TARGET"
        open -n "$TARGET"
        """

        let scriptURL = tmpDir.appendingPathComponent("swap.sh")
        try scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)

        let shProcess = Process()
        shProcess.executableURL = URL(fileURLWithPath: "/bin/sh")
        shProcess.arguments = [scriptURL.path]
        try shProcess.run()

        DispatchQueue.main.async {
            NSApp.terminate(nil)
            exit(0)
        }
    }
}
