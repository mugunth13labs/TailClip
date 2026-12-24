import Foundation

private func printUsage() {
    let usage = """
    TailClip — macOS <-> Android Clipboard & File Sync over Tailscale

    Usage:
      tailclip              Start menu bar app & daemon (default for .app launch)
      tailclip up           Start background daemon if not running and show status
      tailclip down         Stop the running daemon
      tailclip status       Show daemon status and connected Android devices
      tailclip pair [--rotate]
                              Display pairing URI and terminal QR code
      tailclip pause        Pause outbound clipboard sync
      tailclip resume       Resume outbound clipboard sync
      tailclip toggle       Toggle pause state
      tailclip browse [device]
                              Mount and open a connected Android device in Finder
      tailclip photos [device]
                              Open Photo Explorer for a connected Android device
      tailclip plugin list  List installed and available GitHub plugins
      tailclip plugin install <id> [--channel stable|dev]
                              Install a plugin from official TailClip GitHub Releases
      tailclip plugin update <id> [--channel stable|dev]
                              Update an installed plugin from GitHub Releases
      tailclip plugin enable <id>
                              Enable an installed plugin
      tailclip plugin disable <id>
                              Disable an installed plugin
      tailclip plugin remove <id>
                              Uninstall a plugin
      tailclip daemon       Run daemon in the foreground
    """
    print(usage)
}

private func formatBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

private func printStatus(_ response: ControlResponse) {
    let stateLabel = response.paused ? "paused" : "active"
    print("TailClip (\(stateLabel))")
    print("  Host:   \(response.host)")
    if let bind = response.bind, !bind.isEmpty {
        print("  Listen: \(bind):\(response.port)")
    } else {
        print("  Listen: Waiting for Tailscale (100.64.0.0/10)")
    }
    if let memoryBytes = response.memoryBytes {
        print("  Memory: \(ProcessMetrics.formattedMemory(memoryBytes))")
    }
    print("  Clients (\(response.clients.count)):")
    if response.clients.isEmpty {
        print("    (none connected)")
    } else {
        for client in response.clients {
            var suffixes: [String] = []
            if let free = client.freeBytes {
                suffixes.append("\(formatBytes(free)) free")
            }
            if client.supportsFileExplorer {
                suffixes.append("fs-explorer")
            }
            if suffixes.isEmpty {
                print("    - \(client.name)")
            } else {
                print("    - \(client.name) (\(suffixes.joined(separator: ", ")))")
            }
        }
    }
    if let plugins = response.plugins, !plugins.isEmpty {
        print("  Plugins (\(plugins.count)):")
        for plugin in plugins {
            let state: String
            if !plugin.isInstalled {
                state = "available \(plugin.availableVersion ?? "")"
            } else if !plugin.enabled {
                state = "v\(plugin.installedVersion ?? "") disabled"
            } else if plugin.running {
                state = "v\(plugin.installedVersion ?? "") running"
            } else {
                state = "v\(plugin.installedVersion ?? "") stopped"
            }
            print("    - \(plugin.id) (\(state))")
        }
    }
}

private func printPair(_ response: ControlResponse) {
    guard let uri = response.pairingURI, !uri.isEmpty else {
        fputs("Pairing URI unavailable.\n", stderr)
        exit(1)
    }
    print("Pairing URI:")
    print(uri)
    print("")
    let qr = QRGenerator.terminalQR(for: uri, quietZone: 2)
    if !qr.isEmpty {
        print(qr)
    }
}

private final class BlockingResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

private func runBlocking<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = BlockingResultBox<T>()
    Task.detached {
        do {
            let value = try await operation()
            box.result = .success(value)
        } catch {
            box.result = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    switch box.result {
    case .success(let value):
        return value
    case .failure(let error):
        throw error
    case .none:
        throw CancellationError()
    }
}

private func resolveExecutableURL() -> URL {
    if let execURL = Bundle.main.executableURL {
        return execURL
    }
    let arg0 = CommandLine.arguments.first ?? "tailclip"
    if arg0.contains("/") {
        return URL(fileURLWithPath: arg0).standardizedFileURL
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(arg0)
}

private func runUp(config: TailClipConfig) -> Int32 {
    if let existing = try? ControlIPCClient.send(
        ControlRequest(command: "status"),
        to: config.controlSocketURL,
        timeout: 0.5
    ), existing.ok {
        printStatus(existing)
        return 0
    }

    do {
        try config.ensureDirectories()
    } catch {
        fputs("Failed to prepare TailClip directories: \(error)\n", stderr)
        return 1
    }

    let logURL = config.homeDirectory.appendingPathComponent("daemon.log")
    if !FileManager.default.fileExists(atPath: logURL.path) {
        FileManager.default.createFile(
            atPath: logURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
    }

    guard let logHandle = try? FileHandle(forWritingTo: logURL) else {
        fputs("Failed to open daemon log at \(logURL.path)\n", stderr)
        return 1
    }
    _ = try? logHandle.seekToEnd()

    let process = Process()
    process.executableURL = resolveExecutableURL()
    process.arguments = ["daemon"]
    process.environment = ProcessInfo.processInfo.environment
    process.standardInput = FileHandle(forReadingAtPath: "/dev/null")
    process.standardOutput = logHandle
    process.standardError = logHandle

    do {
        try process.run()
    } catch {
        fputs("Failed to spawn daemon: \(error)\n", stderr)
        return 1
    }

    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline {
        if let response = try? ControlIPCClient.send(
            ControlRequest(command: "status"),
            to: config.controlSocketURL,
            timeout: 0.25
        ), response.ok {
            printStatus(response)
            return 0
        }
        if !process.isRunning {
            fputs("Daemon exited prematurely (termination status: \(process.terminationStatus)). See \(logURL.path)\n", stderr)
            return 1
        }
        Thread.sleep(forTimeInterval: 0.1)
    }

    fputs("Timed out waiting for daemon readiness on \(config.controlSocketURL.path). See \(logURL.path)\n", stderr)
    return 1
}

private func sendIPCCommand(
    _ command: String,
    rotate: Bool? = nil,
    pluginID: String? = nil,
    device: String? = nil,
    channel: PluginChannel? = nil,
    timeout: TimeInterval = 2.0,
    config: TailClipConfig
) -> ControlResponse? {
    do {
        let response = try ControlIPCClient.send(
            ControlRequest(
                command: command,
                rotate: rotate,
                pluginID: pluginID,
                device: device,
                channel: channel
            ),
            to: config.controlSocketURL,
            timeout: timeout
        )
        if !response.ok {
            fputs("Command '\(command)' failed: \(response.error ?? "unknown error")\n", stderr)
            return nil
        }
        return response
    } catch {
        fputs("TailClip daemon is not reachable (\(error.localizedDescription)). Run 'tailclip up' first.\n", stderr)
        return nil
    }
}

private func parseChannelFlag(from extraArgs: [String]) -> (channel: PluginChannel?, error: String?) {
    var i = 0
    var selected: PluginChannel?
    while i < extraArgs.count {
        let arg = extraArgs[i]
        if arg == "--channel" {
            guard i + 1 < extraArgs.count else {
                return (nil, "Missing value for --channel (expected 'stable' or 'dev')")
            }
            guard let parsed = PluginChannel(rawValue: extraArgs[i + 1].lowercased()) else {
                return (nil, "Invalid --channel '\(extraArgs[i + 1])' (expected 'stable' or 'dev')")
            }
            selected = parsed
            i += 2
        } else {
            return (nil, "Unknown option: \(arg)")
        }
    }
    return (selected, nil)
}

private func runPluginCommand(subArgs: [String], config: TailClipConfig) -> Int32 {
    guard let subcommand = subArgs.first else {
        fputs("Usage: tailclip plugin <list|install|update|enable|disable|remove> [id]\n", stderr)
        return 2
    }

    switch subcommand {
    case "list":
        if let response = try? ControlIPCClient.send(
            ControlRequest(command: "plugin_list"),
            to: config.controlSocketURL,
            timeout: 2.0
        ), response.ok, let plugins = response.plugins {
            if plugins.isEmpty {
                print("No plugins installed or discovered.")
            } else {
                for plugin in plugins {
                    let installedStr = plugin.installedVersion.map { "v\($0)" } ?? "not installed"
                    let availStr = plugin.availableVersion.map { " (available: v\($0))" } ?? ""
                    let stateStr = plugin.isInstalled
                        ? (plugin.enabled ? (plugin.running ? "running" : "enabled") : "disabled")
                        : "available"
                    print("\(plugin.id)\t\(plugin.name)\t\(installedStr)\t[\(stateStr)]\(availStr)")
                }
            }
            return 0
        }

        // Offline fallback when daemon is not running.
        let installer = PluginInstaller(pluginsDirectory: config.pluginsDirectory)
        let installed = installer.listInstalled()
        if installed.isEmpty {
            print("No plugins installed (daemon not running).")
        } else {
            for (manifest, record) in installed {
                let state = config.isPluginEnabled(manifest.id) ? "enabled" : "disabled"
                print("\(manifest.id)\t\(manifest.name)\tv\(manifest.version)\t[\(state)]\t(\(record.channel.rawValue))")
            }
        }
        return 0

    case "install", "update":
        guard subArgs.count >= 2 else {
            fputs("Usage: tailclip plugin \(subcommand) <id> [--channel stable|dev]\n", stderr)
            return 2
        }
        let pluginID = subArgs[1]
        guard PluginInstaller.isValidPluginID(pluginID) else {
            fputs("Invalid plugin ID '\(pluginID)' (must match ^[a-z0-9-]+$)\n", stderr)
            return 2
        }
        let parsedChannel = parseChannelFlag(from: Array(subArgs.dropFirst(2)))
        if let err = parsedChannel.error {
            fputs("\(err)\n", stderr)
            return 2
        }
        let channel = parsedChannel.channel ?? config.pluginChannel

        if let response = try? ControlIPCClient.send(
            ControlRequest(command: "plugin_\(subcommand)", pluginID: pluginID, channel: channel),
            to: config.controlSocketURL,
            timeout: 60.0
        ) {
            if response.ok {
                print(response.message ?? "Installed plugin '\(pluginID)'.")
                return 0
            } else {
                fputs("Failed to \(subcommand) plugin '\(pluginID)': \(response.error ?? "unknown error")\n", stderr)
                return 1
            }
        }

        // Offline fallback when daemon is not running.
        do {
            try config.ensureDirectories()
            let installer = PluginInstaller(pluginsDirectory: config.pluginsDirectory)
            let record = try runBlocking {
                try await installer.install(pluginID: pluginID, channel: channel)
            }
            print("Installed \(record.id) v\(record.version) (\(record.channel.rawValue)).")
            return 0
        } catch {
            fputs("Failed to \(subcommand) plugin '\(pluginID)': \(error.localizedDescription)\n", stderr)
            return 1
        }

    case "enable", "disable":
        guard subArgs.count == 2 else {
            fputs("Usage: tailclip plugin \(subcommand) <id>\n", stderr)
            return 2
        }
        let pluginID = subArgs[1]
        guard PluginInstaller.isValidPluginID(pluginID) else {
            fputs("Invalid plugin ID '\(pluginID)' (must match ^[a-z0-9-]+$)\n", stderr)
            return 2
        }
        if let response = try? ControlIPCClient.send(
            ControlRequest(command: "plugin_\(subcommand)", pluginID: pluginID),
            to: config.controlSocketURL,
            timeout: 2.0
        ) {
            if response.ok {
                print(response.message ?? "Updated plugin '\(pluginID)'.")
                return 0
            } else {
                fputs("Failed to \(subcommand) plugin '\(pluginID)': \(response.error ?? "unknown error")\n", stderr)
                return 1
            }
        }

        // Offline fallback when daemon is not running.
        var updatedConfig = config
        var disabled = Set(updatedConfig.disabledPlugins)
        if subcommand == "enable" {
            disabled.remove(pluginID)
        } else {
            disabled.insert(pluginID)
        }
        updatedConfig.disabledPlugins = disabled.sorted()
        do {
            try updatedConfig.save()
            print("\(subcommand == "enable" ? "Enabled" : "Disabled") plugin '\(pluginID)'.")
            return 0
        } catch {
            fputs("Failed to update config: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case "remove":
        guard subArgs.count == 2 else {
            fputs("Usage: tailclip plugin remove <id>\n", stderr)
            return 2
        }
        let pluginID = subArgs[1]
        guard PluginInstaller.isValidPluginID(pluginID) else {
            fputs("Invalid plugin ID '\(pluginID)' (must match ^[a-z0-9-]+$)\n", stderr)
            return 2
        }
        if let response = try? ControlIPCClient.send(
            ControlRequest(command: "plugin_remove", pluginID: pluginID),
            to: config.controlSocketURL,
            timeout: 5.0
        ) {
            if response.ok {
                print(response.message ?? "Removed plugin '\(pluginID)'.")
                return 0
            } else {
                fputs("Failed to remove plugin '\(pluginID)': \(response.error ?? "unknown error")\n", stderr)
                return 1
            }
        }

        // Offline fallback when daemon is not running.
        do {
            let installer = PluginInstaller(pluginsDirectory: config.pluginsDirectory)
            try installer.uninstall(pluginID: pluginID)
            var updatedConfig = config
            updatedConfig.disabledPlugins.removeAll { $0 == pluginID }
            try? updatedConfig.save()
            print("Removed plugin '\(pluginID)'.")
            return 0
        } catch {
            fputs("Failed to remove plugin '\(pluginID)': \(error.localizedDescription)\n", stderr)
            return 1
        }

    default:
        fputs("Unknown plugin subcommand: \(subcommand)\n", stderr)
        fputs("Usage: tailclip plugin <list|install|update|enable|disable|remove> [id]\n", stderr)
        return 2
    }
}

let args = Array(CommandLine.arguments.dropFirst())

if args.isEmpty || args[0].hasPrefix("-psn_") {
    DaemonApp.run()
    exit(0)
}

let command = args[0]

switch command {
case "daemon":
    DaemonApp.run()
    exit(0)

case "-h", "--help", "help":
    printUsage()
    exit(0)

default:
    let config: TailClipConfig
    do {
        config = try TailClipConfig.load()
    } catch {
        fputs("Failed to load TailClip configuration: \(error)\n", stderr)
        exit(1)
    }

    switch command {
    case "up":
        exit(runUp(config: config))

    case "down":
        if let response = try? ControlIPCClient.send(
            ControlRequest(command: "down"),
            to: config.controlSocketURL,
            timeout: 2.0
        ), response.ok {
            print("TailClip stopped.")
            exit(0)
        } else {
            print("TailClip is not running.")
            exit(0)
        }

    case "status":
        guard let response = sendIPCCommand("status", config: config) else { exit(1) }
        printStatus(response)
        exit(0)

    case "pair":
        let extraArgs = Array(args.dropFirst())
        let rotate = extraArgs.contains("--rotate")
        let unknown = extraArgs.filter { $0 != "--rotate" }
        if !unknown.isEmpty {
            fputs("Unknown option for 'pair': \(unknown.joined(separator: " "))\n", stderr)
            exit(2)
        }
        guard let response = sendIPCCommand("pair", rotate: rotate, config: config) else { exit(1) }
        printPair(response)
        exit(0)

    case "pause":
        guard let response = sendIPCCommand("pause", config: config) else { exit(1) }
        print("Sync \(response.paused ? "paused" : "active").")
        exit(0)

    case "resume":
        guard let response = sendIPCCommand("resume", config: config) else { exit(1) }
        print("Sync \(response.paused ? "paused" : "active").")
        exit(0)

    case "toggle":
        guard let response = sendIPCCommand("toggle", config: config) else { exit(1) }
        print("Sync \(response.paused ? "paused" : "active").")
        exit(0)

    case "plugin":
        exit(runPluginCommand(subArgs: Array(args.dropFirst()), config: config))

    case "browse":
        let deviceQuery = args.dropFirst().joined(separator: " ")
        let normalizedQuery = deviceQuery.isEmpty ? nil : deviceQuery
        guard let response = sendIPCCommand(
            "browse",
            device: normalizedQuery,
            timeout: 15.0,
            config: config
        ) else { exit(1) }
        print(response.message ?? "Opened device in Finder.")
        exit(0)

    case "photos":
        let deviceQuery = args.dropFirst().joined(separator: " ")
        let normalizedQuery = deviceQuery.isEmpty ? nil : deviceQuery
        guard let response = sendIPCCommand(
            "photos",
            device: normalizedQuery,
            timeout: 15.0,
            config: config
        ) else { exit(1) }
        print(response.message ?? "Opened Photo Explorer.")
        exit(0)

    default:
        fputs("Unknown command: \(command)\n\n", stderr)
        printUsage()
        exit(2)
    }
}
