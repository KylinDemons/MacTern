import AppKit
import Darwin
import Network

enum LocalNetworkPermission {
    enum Status: Sendable {
        case allowed, blocked, unavailable
    }

    private static let queue = DispatchQueue(label: "com.mactern.MacTern.local-network-permission", qos: .utility)

    static var isRequired: Bool {
        if #available(macOS 15, *) { return true }
        return false
    }

    static func check() async -> Status? {
        guard #available(macOS 15, *) else { return nil }
        let endpoints = localEndpoints()
        return await withTaskGroup(of: Status.self) { group in
            for endpoint in endpoints {
                group.addTask { await probe(endpoint, timeout: .seconds(6), waitForApproval: true) }
            }
            var result = Status.unavailable
            for await status in group {
                if status == .allowed {
                    group.cancelAll()
                    return .allowed
                }
                if status == .blocked { result = .blocked }
            }
            return result
        }
    }

    @available(macOS 15, *)
    static func isBlocked(_ endpoint: NWEndpoint) async -> Bool {
        await probe(endpoint, timeout: .milliseconds(750), waitForApproval: false) == .blocked
    }

    @MainActor
    static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    @available(macOS 15, *)
    private static func probe(_ endpoint: NWEndpoint, timeout: Duration, waitForApproval: Bool) async -> Status {
        guard !Task.isCancelled else { return .unavailable }
        // A connected UDP socket exercises local network policy without sending a datagram.
        let connection = NWConnection(to: endpoint, using: .udp)
        let (updates, continuation) = AsyncStream<Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready:
                continuation.yield(.allowed)
                continuation.finish()
            case .waiting, .failed:
                let path = connection?.currentPath
                let blocked = path?.status == .unsatisfied && path?.unsatisfiedReason == .localNetworkDenied
                continuation.yield(blocked ? .blocked : .unavailable)
                if case .failed = state { continuation.finish() }
            case .cancelled:
                continuation.finish()
            default:
                break
            }
        }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            continuation.finish()
        }
        defer {
            deadline.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.finish()
        }
        connection.start(queue: queue)

        var result = Status.unavailable
        for await status in updates {
            result = status
            if status == .allowed || (status == .blocked && !waitForApproval) { return status }
        }
        return result
    }

    private static func localEndpoints() -> Set<NWEndpoint> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }

        let activeLAN = UInt32(IFF_UP | IFF_RUNNING | IFF_BROADCAST)
        let port: NWEndpoint.Port = 9
        var endpoints: Set<NWEndpoint> = []
        for item in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let entry = item.pointee
            guard entry.ifa_flags & activeLAN == activeLAN, let name = entry.ifa_name,
                  let address = entry.ifa_addr else { continue }
            let scope = String(cString: name)

            if address.pointee.sa_family == AF_INET6 {
                // Link-local unicast stays on the selected interface, including on IPv6-only networks.
                let ip = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                guard ip.__u6_addr.__u6_addr8.0 == 0xfe, ip.__u6_addr.__u6_addr8.1 & 0xc0 == 0x80 else { continue }
                let hostID = (0..<4).map { _ in String(UInt16.random(in: 1...UInt16.max), radix: 16) }
                    .joined(separator: ":")
                if let peer = IPv6Address("fe80::\(hostID)%\(scope)") {
                    endpoints.insert(.hostPort(host: .ipv6(peer), port: port))
                }
            } else if address.pointee.sa_family == AF_INET, let netmask = entry.ifa_netmask {
                let local = ipv4Value(address)
                let mask = ipv4Value(netmask)
                let hostMask = ~mask
                guard local != 0, mask != 0, hostMask > 0 else { continue }
                let adjacent = local ^ 1
                let hostPart = adjacent & hostMask
                let peer = hostMask > 1 && (hostPart == 0 || hostPart == hostMask) ? local ^ 2 : adjacent
                if let peerAddress = IPv4Address("\(IPv4Subnet.formatAddress(peer))%\(scope)") {
                    endpoints.insert(.hostPort(host: .ipv4(peerAddress), port: port))
                }
            }
        }
        return endpoints
    }

    private static func ipv4Value(_ address: UnsafePointer<sockaddr>) -> UInt32 {
        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
        }
    }
}
