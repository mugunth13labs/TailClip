import Foundation
import Network
import Darwin

struct TailscaleInterface: Sendable, Equatable {
    let ipAddress: String
    let interfaceName: String
}

final class TailscaleNetworkMonitor: @unchecked Sendable {
    private let onNetworkChange: @Sendable (TailscaleInterface?) -> Void
    private let queue = DispatchQueue(label: "com.mugunth13labs.tailclip13.network-monitor")
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var lastInterface: TailscaleInterface?
    private var hasReportedInitial = false

    init(onNetworkChange: @escaping @Sendable (TailscaleInterface?) -> Void) {
        self.onNetworkChange = onNetworkChange
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        guard monitor == nil else {
            lock.unlock()
            return
        }
        let pathMonitor = NWPathMonitor()
        monitor = pathMonitor
        hasReportedInitial = false
        lastInterface = Self.detectTailscaleIPv4()
        lock.unlock()

        pathMonitor.pathUpdateHandler = { [weak self] _ in
            self?.handlePathUpdate()
        }
        pathMonitor.start(queue: queue)
    }

    func stop() {
        lock.lock()
        let activeMonitor = monitor
        monitor = nil
        lock.unlock()
        activeMonitor?.cancel()
    }

    private func handlePathUpdate() {
        let current = Self.detectTailscaleIPv4()
        let callback: (@Sendable (TailscaleInterface?) -> Void)?

        lock.lock()
        if !hasReportedInitial || current != lastInterface {
            hasReportedInitial = true
            lastInterface = current
            callback = onNetworkChange
        } else {
            callback = nil
        }
        lock.unlock()

        if let callback {
            callback(current)
        }
    }

    static func isTailscaleCGNAT(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else {
            return false
        }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        return (hostOrder & 0xFFC0_0000) == 0x6440_0000
    }

    static func detectTailscaleIPv4() -> TailscaleInterface? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return nil
        }
        defer { freeifaddrs(firstAddr) }

        var fallbackMatch: TailscaleInterface?
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let ptr = cursor {
            let iface = ptr.pointee
            cursor = iface.ifa_next

            guard let sa = iface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let flags = Int32(iface.ifa_flags)
            let isUpAndRunning = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUpAndRunning && !isLoopback else {
                continue
            }

            var sin = sockaddr_in()
            memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = sin.sin_addr
            guard inet_ntop(AF_INET, &sinAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }

            let ip = String(cString: buffer)
            guard isTailscaleCGNAT(ip) else {
                continue
            }

            let name = String(cString: iface.ifa_name)
            let candidate = TailscaleInterface(ipAddress: ip, interfaceName: name)
            if name.hasPrefix("utun") {
                return candidate
            }
            if fallbackMatch == nil {
                fallbackMatch = candidate
            }
        }

        return fallbackMatch
    }

    static func resolvePairingHost(bindAddress: String, fallbackHost: String) -> String {
        let trimmed = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != "0.0.0.0" {
            return trimmed
        }
        return fallbackHost
    }
}
