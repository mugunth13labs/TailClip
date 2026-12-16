import Foundation
import Security

enum TailClipConfigError: Error, LocalizedError {
    case invalidPort(String)
    case tokenGenerationFailed
    case tokenWriteFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidPort(let raw):
            return "Invalid TAILCLIP_PORT value: \(raw)"
        case .tokenGenerationFailed:
            return "Failed to generate cryptographically random token"
        case .tokenWriteFailed(let code):
            return "Failed to write token file (errno \(code))"
        }
    }
}

struct TailClipConfig: Codable, Sendable, Equatable {
    var homeDirectory: URL
    var downloadsDirectory: URL
    var bindAddressOverride: String?
    var port: UInt16
    var hostName: String
    var paused: Bool
    var lastTargetDeviceName: String?
    var pluginChannel: PluginChannel
    var disabledPlugins: [String]

    init(
        homeDirectory: URL,
        downloadsDirectory: URL,
        bindAddressOverride: String? = nil,
        port: UInt16 = 9913,
        hostName: String = TailClipConfig.defaultHostName(),
        paused: Bool = false,
        lastTargetDeviceName: String? = nil,
        pluginChannel: PluginChannel = .dev,
        disabledPlugins: [String] = []
    ) {
        self.homeDirectory = homeDirectory
        self.downloadsDirectory = downloadsDirectory
        self.bindAddressOverride = bindAddressOverride
        self.port = port
        self.hostName = hostName
        self.paused = paused
        self.lastTargetDeviceName = lastTargetDeviceName
        self.pluginChannel = pluginChannel
        self.disabledPlugins = disabledPlugins
    }

    var tokenFileURL: URL {
        homeDirectory.appendingPathComponent("token", isDirectory: false)
    }

    var configFileURL: URL {
        homeDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    var controlSocketURL: URL {
        homeDirectory.appendingPathComponent("control.sock", isDirectory: false)
    }

    var pluginsDirectory: URL {
        homeDirectory.appendingPathComponent("plugins", isDirectory: true)
    }

    var pluginSocketURL: URL {
        homeDirectory.appendingPathComponent("plugins.sock", isDirectory: false)
    }

    func isPluginEnabled(_ id: String) -> Bool {
        !disabledPlugins.contains(id)
    }

    static func defaultHostName() -> String {
        if let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localized.isEmpty {
            return localized
        }
        let raw = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = raw.hasSuffix(".local") ? String(raw.dropLast(6)) : raw
        return stripped.isEmpty ? "Mac" : stripped
    }

    private struct PersistedConfig: Codable {
        var bindAddressOverride: String?
        var port: UInt16?
        var hostName: String?
        var paused: Bool?
        var lastTargetDeviceName: String?
        var pluginChannel: PluginChannel?
        var disabledPlugins: [String]?
    }

    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> TailClipConfig {
        let fm = FileManager.default
        let userHome = fm.homeDirectoryForCurrentUser

        let homeDirectory: URL
        if let rawHome = environment["TAILCLIP_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawHome.isEmpty {
            let expanded = (rawHome as NSString).expandingTildeInPath
            homeDirectory = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            homeDirectory = userHome
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("tailclip", isDirectory: true)
        }

        let downloadsDirectory: URL
        if let rawDownloads = environment["TAILCLIP_DOWNLOADS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDownloads.isEmpty {
            let expanded = (rawDownloads as NSString).expandingTildeInPath
            downloadsDirectory = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            downloadsDirectory = userHome
                .appendingPathComponent("Downloads", isDirectory: true)
        }

        var config = TailClipConfig(
            homeDirectory: homeDirectory,
            downloadsDirectory: downloadsDirectory,
            bindAddressOverride: nil,
            port: 9913,
            hostName: defaultHostName(),
            paused: false,
            lastTargetDeviceName: nil,
            pluginChannel: .dev,
            disabledPlugins: []
        )

        let configURL = homeDirectory.appendingPathComponent("config.json", isDirectory: false)
        if fm.fileExists(atPath: configURL.path),
           let data = try? Data(contentsOf: configURL),
           let persisted = try? JSONDecoder().decode(PersistedConfig.self, from: data) {
            if let persistedBind = persisted.bindAddressOverride, !persistedBind.isEmpty {
                config.bindAddressOverride = persistedBind
            }
            if let persistedPort = persisted.port {
                config.port = persistedPort
            }
            if let persistedHost = persisted.hostName, !persistedHost.isEmpty {
                config.hostName = persistedHost
            }
            if let persistedPaused = persisted.paused {
                config.paused = persistedPaused
            }
            config.lastTargetDeviceName = persisted.lastTargetDeviceName
            if let persistedChannel = persisted.pluginChannel {
                config.pluginChannel = persistedChannel
            }
            if let persistedDisabled = persisted.disabledPlugins {
                config.disabledPlugins = persistedDisabled
            }
        }

        if let rawBind = environment["TAILCLIP_BIND"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawBind.isEmpty {
            config.bindAddressOverride = rawBind
        }

        if let rawPort = environment["TAILCLIP_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPort.isEmpty {
            guard let parsed = UInt16(rawPort) else {
                throw TailClipConfigError.invalidPort(rawPort)
            }
            config.port = parsed
        }

        if let rawChannel = environment["TAILCLIP_PLUGIN_CHANNEL"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsedChannel = PluginChannel(rawValue: rawChannel) {
            config.pluginChannel = parsedChannel
        }

        return config
    }

    func ensureDirectories() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: homeDirectory.path) {
            try fm.createDirectory(
                at: homeDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: homeDirectory.path)

        if !fm.fileExists(atPath: pluginsDirectory.path) {
            try fm.createDirectory(
                at: pluginsDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pluginsDirectory.path)

        if !fm.fileExists(atPath: downloadsDirectory.path) {
            try fm.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        }
    }

    func loadOrCreateToken() throws -> String {
        try ensureDirectories()
        let fm = FileManager.default
        if fm.fileExists(atPath: tokenFileURL.path),
           let raw = try? String(contentsOf: tokenFileURL, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if Self.isValidHexToken(trimmed) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFileURL.path)
                return trimmed
            }
        }
        return try rotateToken()
    }

    func rotateToken() throws -> String {
        try ensureDirectories()
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw TailClipConfigError.tokenGenerationFailed
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let content = Array((token + "\n").utf8)

        let fd = open(tokenFileURL.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw TailClipConfigError.tokenWriteFailed(errno)
        }
        defer { close(fd) }
        _ = fchmod(fd, S_IRUSR | S_IWUSR)

        var written = 0
        while written < content.count {
            let n = content.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return write(fd, base.advanced(by: written), content.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw TailClipConfigError.tokenWriteFailed(errno)
            }
            written += n
        }
        return token
    }

    func save() throws {
        try ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: configFileURL, options: .atomic)
    }

    func pairingURI(host: String, port: UInt16, token: String) -> String {
        var components = URLComponents()
        components.scheme = "tailclip"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "token", value: token.lowercased()),
            URLQueryItem(name: "name", value: hostName)
        ]
        return components.string ?? "tailclip://pair?host=\(host)&port=\(port)&token=\(token.lowercased())"
    }

    func uniqueDownloadURL(for filename: String) -> URL {
        let sanitized = Self.sanitizeFilename(filename)
        let fm = FileManager.default
        let initial = downloadsDirectory.appendingPathComponent(sanitized, isDirectory: false)
        if !fm.fileExists(atPath: initial.path) {
            return initial
        }

        let nsName = sanitized as NSString
        let ext = nsName.pathExtension
        let base = ext.isEmpty ? sanitized : nsName.deletingPathExtension

        var counter = 1
        while true {
            let candidateName = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            let candidate = downloadsDirectory.appendingPathComponent(candidateName, isDirectory: false)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }

    static func sanitizeFilename(_ name: String, fallback: String = "clip.bin") -> String {
        let normalizedSlashes = name.replacingOccurrences(of: "\\", with: "/")
        let lastComponent = (normalizedSlashes as NSString).lastPathComponent

        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(lastComponent.unicodeScalars.count)
        for scalar in lastComponent.unicodeScalars {
            if scalar.value == 0 || CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            if scalar == "/" || scalar == "\\" {
                scalars.append("_")
            } else {
                scalars.append(scalar)
            }
        }
        var cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return fallback
        }

        let maxUtf8Bytes = 255
        if cleaned.utf8.count > maxUtf8Bytes {
            let ns = cleaned as NSString
            let ext = ns.pathExtension
            let extSuffix = ext.isEmpty ? "" : ".\(ext)"
            let extBytes = extSuffix.utf8.count
            if !ext.isEmpty && extBytes < 64 {
                let baseBudget = maxUtf8Bytes - extBytes
                let base = utf8Prefix(ns.deletingPathExtension, maxBytes: baseBudget)
                cleaned = base.isEmpty ? fallback : "\(base)\(extSuffix)"
            } else {
                let truncated = utf8Prefix(cleaned, maxBytes: maxUtf8Bytes)
                cleaned = truncated.isEmpty ? fallback : truncated
            }
        }

        return cleaned
    }

    private static func utf8Prefix(_ string: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        var used = 0
        for ch in string {
            let len = String(ch).utf8.count
            if used + len > maxBytes { break }
            result.append(ch)
            used += len
        }
        return result
    }

    func availableDownloadBytes() -> UInt64? {
        let fm = FileManager.default
        var probeURL = downloadsDirectory
        while !fm.fileExists(atPath: probeURL.path) {
            let parent = probeURL.deletingLastPathComponent()
            if parent.path == probeURL.path { break }
            probeURL = parent
        }

        if let values = try? probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage,
           important >= 0 {
            return UInt64(important)
        }
        if let values = try? probeURL.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let regular = values.volumeAvailableCapacity,
           regular >= 0 {
            return UInt64(regular)
        }
        return nil
    }

    static func isValidHexToken(_ value: String) -> Bool {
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
}
