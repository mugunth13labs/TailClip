import Foundation

enum ShareMode: String, Codable, Sendable, Equatable {
    case ro
    case rw
}

struct RemoteShareInfo: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let mode: ShareMode

    init(id: String, name: String, mode: ShareMode) {
        self.id = id
        self.name = name
        self.mode = mode
    }
}

struct RemoteFSServerInfo: Codable, Sendable, Equatable {
    let host: String
    let port: UInt16
    let shares: [RemoteShareInfo]

    init(host: String, port: UInt16, shares: [RemoteShareInfo]) {
        self.host = host
        self.port = port
        self.shares = shares
    }
}

enum PluginMenuActionScope: String, Codable, Sendable, Equatable {
    case perDevice = "per_device"
    case global
}

struct PluginMenuAction: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let scope: PluginMenuActionScope

    init(id: String, title: String, scope: PluginMenuActionScope) {
        self.id = id
        self.title = title
        self.scope = scope
    }
}

struct PluginManifest: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let version: String
    let executable: String
    let capabilities: [String]
    let menuActions: [PluginMenuAction]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case version
        case executable
        case capabilities
        case menuActions = "menu_actions"
    }

    init(
        id: String,
        name: String,
        version: String,
        executable: String,
        capabilities: [String] = [],
        menuActions: [PluginMenuAction] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.executable = executable
        self.capabilities = capabilities
        self.menuActions = menuActions
    }
}

enum PluginChannel: String, Codable, Sendable, Equatable, CaseIterable {
    case stable
    case dev
}

struct PluginRegistryEntry: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let version: String
    let description: String?
    let capabilities: [String]?
    let assetURL: String
    let sha256: String
    let size: UInt64?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case version
        case description
        case capabilities
        case assetURL = "asset_url"
        case sha256
        case size
    }

    init(
        id: String,
        name: String,
        version: String,
        description: String? = nil,
        capabilities: [String]? = nil,
        assetURL: String,
        sha256: String,
        size: UInt64? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.capabilities = capabilities
        self.assetURL = assetURL
        self.sha256 = sha256
        self.size = size
    }
}

struct PluginRegistry: Codable, Sendable, Equatable {
    let schemaVersion: Int?
    let generatedAt: String?
    let plugins: [PluginRegistryEntry]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case plugins
    }

    init(
        schemaVersion: Int? = 1,
        generatedAt: String? = nil,
        plugins: [PluginRegistryEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.plugins = plugins
    }
}

struct InstalledPluginRecord: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let version: String
    let channel: PluginChannel
    let installedAt: Date
    let assetURL: String
    let binarySHA256: String

    enum CodingKeys: String, CodingKey {
        case id
        case version
        case channel
        case installedAt = "installed_at"
        case assetURL = "asset_url"
        case binarySHA256 = "binary_sha256"
    }

    init(
        id: String,
        version: String,
        channel: PluginChannel,
        installedAt: Date = Date(),
        assetURL: String,
        binarySHA256: String
    ) {
        self.id = id
        self.version = version
        self.channel = channel
        self.installedAt = installedAt
        self.assetURL = assetURL
        self.binarySHA256 = binarySHA256
    }
}

struct PluginMountState: Codable, Sendable, Equatable {
    let pluginID: String
    let deviceID: UUID
    let deviceName: String
    let mounted: Bool
    let mountPath: String?

    enum CodingKeys: String, CodingKey {
        case pluginID = "plugin_id"
        case deviceID = "device_id"
        case deviceName = "device_name"
        case mounted
        case mountPath = "mount_path"
    }
}

struct PluginStatusSummary: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let installedVersion: String?
    let availableVersion: String?
    let enabled: Bool
    let running: Bool
    let channel: PluginChannel?
    let capabilities: [String]
    let menuActions: [PluginMenuAction]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case installedVersion = "installed_version"
        case availableVersion = "available_version"
        case enabled
        case running
        case channel
        case capabilities
        case menuActions = "menu_actions"
    }

    var isInstalled: Bool {
        installedVersion != nil
    }

    var hasUpdate: Bool {
        guard let installed = installedVersion, let available = availableVersion else {
            return false
        }
        return installed != available
    }

    init(
        id: String,
        name: String,
        installedVersion: String? = nil,
        availableVersion: String? = nil,
        enabled: Bool = false,
        running: Bool = false,
        channel: PluginChannel? = nil,
        capabilities: [String] = [],
        menuActions: [PluginMenuAction] = []
    ) {
        self.id = id
        self.name = name
        self.installedVersion = installedVersion
        self.availableVersion = availableVersion
        self.enabled = enabled
        self.running = running
        self.channel = channel
        self.capabilities = capabilities
        self.menuActions = menuActions
    }
}

enum PluginIPCMessage: Codable, Sendable, Equatable {
    case register(pluginID: String, version: String)
    case statusUpdate(pluginID: String, deviceID: String, deviceName: String?, mounted: Bool, mountPath: String?)
    case actionResult(requestID: String, ok: Bool, error: String?)
    case deviceConnected(device: ConnectedClientInfo)
    case deviceUpdated(device: ConnectedClientInfo)
    case deviceDisconnected(deviceID: String)
    case invokeAction(requestID: String, actionID: String, deviceID: String?)
    case shutdown

    private enum CodingKeys: String, CodingKey {
        case type
        case pluginID = "plugin_id"
        case version
        case deviceID = "device_id"
        case deviceName = "device_name"
        case mounted
        case mountPath = "mount_path"
        case requestID = "request_id"
        case ok
        case error
        case device
        case actionID = "action_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "register":
            let pluginID = try container.decode(String.self, forKey: .pluginID)
            let version = try container.decode(String.self, forKey: .version)
            self = .register(pluginID: pluginID, version: version)

        case "status_update":
            let pluginID = try container.decode(String.self, forKey: .pluginID)
            let deviceID = try container.decode(String.self, forKey: .deviceID)
            let deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
            let mounted = try container.decode(Bool.self, forKey: .mounted)
            let mountPath = try container.decodeIfPresent(String.self, forKey: .mountPath)
            self = .statusUpdate(
                pluginID: pluginID,
                deviceID: deviceID,
                deviceName: deviceName,
                mounted: mounted,
                mountPath: mountPath
            )

        case "action_result":
            let requestID = try container.decode(String.self, forKey: .requestID)
            let ok = try container.decode(Bool.self, forKey: .ok)
            let error = try container.decodeIfPresent(String.self, forKey: .error)
            self = .actionResult(requestID: requestID, ok: ok, error: error)

        case "device_connected":
            let device = try container.decode(ConnectedClientInfo.self, forKey: .device)
            self = .deviceConnected(device: device)

        case "device_updated":
            let device = try container.decode(ConnectedClientInfo.self, forKey: .device)
            self = .deviceUpdated(device: device)

        case "device_disconnected":
            let deviceID = try container.decode(String.self, forKey: .deviceID)
            self = .deviceDisconnected(deviceID: deviceID)

        case "invoke_action":
            let requestID = try container.decode(String.self, forKey: .requestID)
            let actionID = try container.decode(String.self, forKey: .actionID)
            let deviceID = try container.decodeIfPresent(String.self, forKey: .deviceID)
            self = .invokeAction(requestID: requestID, actionID: actionID, deviceID: deviceID)

        case "shutdown":
            self = .shutdown

        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown PluginIPCMessage type: \(type)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .register(let pluginID, let version):
            try container.encode("register", forKey: .type)
            try container.encode(pluginID, forKey: .pluginID)
            try container.encode(version, forKey: .version)

        case .statusUpdate(let pluginID, let deviceID, let deviceName, let mounted, let mountPath):
            try container.encode("status_update", forKey: .type)
            try container.encode(pluginID, forKey: .pluginID)
            try container.encode(deviceID, forKey: .deviceID)
            try container.encodeIfPresent(deviceName, forKey: .deviceName)
            try container.encode(mounted, forKey: .mounted)
            try container.encodeIfPresent(mountPath, forKey: .mountPath)

        case .actionResult(let requestID, let ok, let error):
            try container.encode("action_result", forKey: .type)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(ok, forKey: .ok)
            try container.encodeIfPresent(error, forKey: .error)

        case .deviceConnected(let device):
            try container.encode("device_connected", forKey: .type)
            try container.encode(device, forKey: .device)

        case .deviceUpdated(let device):
            try container.encode("device_updated", forKey: .type)
            try container.encode(device, forKey: .device)

        case .deviceDisconnected(let deviceID):
            try container.encode("device_disconnected", forKey: .type)
            try container.encode(deviceID, forKey: .deviceID)

        case .invokeAction(let requestID, let actionID, let deviceID):
            try container.encode("invoke_action", forKey: .type)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(actionID, forKey: .actionID)
            try container.encodeIfPresent(deviceID, forKey: .deviceID)

        case .shutdown:
            try container.encode("shutdown", forKey: .type)
        }
    }
}
