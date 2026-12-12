import Foundation

private func printUsage() {
    let usage = """
    TailClip13 — macOS <-> Android Clipboard & File Sync over Tailscale

    Usage:
      tailclip13              Start menu bar app & daemon (default for .app launch)
      tailclip13 up           Start background daemon if not running and show status
      tailclip13 down         Stop the running daemon
      tailclip13 status       Show daemon status and connected Android devices
      tailclip13 pair [--rotate]
                              Display pairing URI and terminal QR code
      tailclip13 pause        Pause outbound clipboard sync
      tailclip13 resume       Resume outbound clipboard sync
      tailclip13 toggle       Toggle pause state
      tailclip13 daemon       Run daemon in the foreground
    """
    print(usage)
}

private func formatBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

private func printStatus(_ response: ControlResponse) {
    let stateLabel = response.paused ? "paused" : "active"
    print("TailClip13 (\(stateLabel))")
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
            if let free = client.freeBytes {
                print("    - \(client.name) (\(formatBytes(free)) free)")
            } else {
                print("    - \(client.name)")
            }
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

private func resolveExecutableURL() -> URL {
    if let execURL = Bundle.main.executableURL {
        return execURL
    }
    let arg0 = CommandLine.arguments.first ?? "tailclip13"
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
        fputs("Failed to prepare TailClip13 directories: \(error)\n", stderr)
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
    config: TailClipConfig
) -> ControlResponse? {
    do {
        let response = try ControlIPCClient.send(
            ControlRequest(command: command, rotate: rotate),
            to: config.controlSocketURL,
            timeout: 2.0
        )
        if !response.ok {
            fputs("Command '\(command)' failed: \(response.error ?? "unknown error")\n", stderr)
            return nil
        }
        return response
    } catch {
        fputs("TailClip13 daemon is not reachable (\(error.localizedDescription)). Run 'tailclip13 up' first.\n", stderr)
        return nil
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
        fputs("Failed to load TailClip13 configuration: \(error)\n", stderr)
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
            print("TailClip13 stopped.")
            exit(0)
        } else {
            print("TailClip13 is not running.")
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

    default:
        fputs("Unknown command: \(command)\n\n", stderr)
        printUsage()
        exit(2)
    }
}
