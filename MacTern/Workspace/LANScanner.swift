import Darwin
import Foundation
import SystemConfiguration

struct LANScanInterface: Identifiable, Sendable {
    let name: String
    let displayName: String
    let index: UInt32
    let address: UInt32
    let subnet: IPv4Subnet
    let gateway: UInt32?
    let macAddress: String?
    let ipv6Addresses: [String]

    var id: String { "\(name)/\(address)" }

    var label: String {
        let adapter = displayName == name ? name : "\(displayName) (\(name))"
        return "\(adapter) · \(IPv4Subnet.formatAddress(address))"
    }

    static func read() -> [Self] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }

        let ports = SCNetworkInterfaceCopyAll() as NSArray
        var names: [String: String] = [:]
        for case let port as SCNetworkInterface in ports {
            guard let key = SCNetworkInterfaceGetBSDName(port).map({ $0 as String }) else { continue }
            names[key] = SCNetworkInterfaceGetLocalizedDisplayName(port).map { $0 as String }
        }
        let globalIPv4 = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let primary = globalIPv4?[kSCDynamicStorePropNetPrimaryInterface as String] as? String
        var ipv6: [String: Set<String>] = [:]
        var linkAddresses: [String: String] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            guard let name = entry.ifa_name, let address = entry.ifa_addr else { continue }
            if address.pointee.sa_family == AF_INET6, let numeric = LANDeviceDiscovery.numericAddress(address) {
                ipv6[String(cString: name), default: []].insert(numeric)
            } else if address.pointee.sa_family == AF_LINK {
                linkAddresses[String(cString: name)] = linkAddress(address)
            }
        }

        var interfaces: [Self] = []
        var seen: Set<String> = []
        var next: UnsafeMutablePointer<ifaddrs>? = head
        while let current = next {
            let entry = current.pointee
            next = entry.ifa_next
            let activeFlags = UInt32(IFF_UP | IFF_RUNNING)
            guard entry.ifa_flags & activeFlags == activeFlags, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let namePointer = entry.ifa_name, let addressPointer = entry.ifa_addr,
                  let maskPointer = entry.ifa_netmask, addressPointer.pointee.sa_family == AF_INET else { continue }
            let name = String(cString: namePointer)
            let index = if_nametoindex(name)
            let address = addressPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let mask = maskPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard index != 0, address != 0,
                  let subnet = try? IPv4Subnet(address: IPv4Subnet.formatAddress(address),
                                               prefixOrMask: IPv4Subnet.formatAddress(mask)) else { continue }
            let state = SCDynamicStoreCopyValue(nil, "State:/Network/Interface/\(name)/IPv4" as CFString) as? [String: Any]
            let routerKey = kSCPropNetIPv4Router as String
            let router = state?[routerKey] as? String ?? (primary == name ? globalIPv4?[routerKey] as? String : nil)
            let gateway = router.flatMap(IPv4Subnet.parseAddress)
            let interface = Self(name: name, displayName: names[name] ?? name, index: index,
                                 address: address, subnet: subnet, gateway: gateway,
                                 macAddress: linkAddresses[name],
                                 ipv6Addresses: ipv6[name]?.sorted() ?? [])
            if seen.insert(interface.id).inserted { interfaces.append(interface) }
        }
        return interfaces.sorted { lhs, rhs in
            if lhs.name == rhs.name { return lhs.address < rhs.address }
            if lhs.name == primary { return true }
            if rhs.name == primary { return false }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static func linkAddress(_ address: UnsafePointer<sockaddr>) -> String? {
        let bytes = UnsafeRawBufferPointer(start: address, count: Int(address.pointee.sa_len))
        guard let data = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data), data <= bytes.count,
              let nameLength = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_nlen), nameLength < data,
              let addressLength = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_alen), addressLength < data,
              bytes[addressLength] == 6 else { return nil }
        let start = data + Int(bytes[nameLength])
        guard start + 6 <= bytes.count else { return nil }
        return LANDeviceDiscovery.formatMAC(Array(bytes[start..<(start + 6)]))
    }
}

struct LANScanRequest: Sendable {
    let interface: LANScanInterface
    let targets: [UInt32]

    init(interface: LANScanInterface, cidr: String) throws {
        guard let subnet = try? IPv4Subnet(address: cidr, prefixOrMask: "") else {
            throw LANScanner.Issue.invalidCIDR
        }
        guard subnet.prefixLength >= 16 else { throw LANScanner.Issue.rangeTooLarge }

        let range = subnet.usableAddresses
        guard Self.isUnicast(range.lowerBound), Self.isUnicast(range.upperBound) else {
            throw LANScanner.Issue.invalidRange
        }
        let localSubnet = interface.subnet
        let reserved = localSubnet.broadcastAddress.map { [localSubnet.networkAddress, $0].compactMap(IPv4Subnet.parseAddress) } ?? []
        let targets = range.filter { $0 == interface.address || !reserved.contains($0) }
        guard !targets.isEmpty else { throw LANScanner.Issue.invalidRange }

        self.interface = interface
        self.targets = targets
    }

    private static func isUnicast(_ address: UInt32) -> Bool {
        let firstOctet = address >> 24
        return (1..<224).contains(firstOctet) && firstOctet != 127
    }
}

enum LANScanner {
    enum Issue: LocalizedError {
        case invalidCIDR, rangeTooLarge, invalidRange, interfaceUnavailable, accessDenied, probeFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidCIDR: String(localized: "Enter an IPv4 subnet in CIDR notation, such as 192.168.1.0/24.")
            case .rangeTooLarge: String(localized: "Enter an IPv4 subnet from /16 to /32.")
            case .invalidRange: String(localized: "Enter a subnet with usable unicast IPv4 addresses.")
            case .interfaceUnavailable: String(localized: "The selected interface is unavailable. Refresh the interface list and try again.")
            case .accessDenied: String(localized: "Allow MacTern to access the local network in System Settings.")
            case .probeFailed(let detail): String(localized: "Could not scan the local network. \(detail)")
            }
        }
    }

    struct Host: Identifiable, Sendable {
        enum Evidence: String, CaseIterable, Sendable {
            case local, echoReply, tcpReply, bonjour, upnp, netBIOS

            var label: String {
                switch self {
                case .local: String(localized: "This Mac")
                case .echoReply: "ICMP"
                case .tcpReply: "TCP"
                case .bonjour: "Bonjour"
                case .upnp: "UPnP"
                case .netBIOS: "NetBIOS"
                }
            }
        }

        let id: UInt32
        var evidence: Set<Evidence> = []
        var latency: Duration?
        var info = LANDeviceInfo()

        var address: String { IPv4Subnet.formatAddress(id) }

        mutating func merge(_ other: Self) {
            evidence.formUnion(other.evidence)
            latency = other.latency ?? latency
            info.merge(other.info)
        }
    }

    private static let batchSize = 64
    private static let echoWindow: Duration = .milliseconds(350)
    private static let tcpWindow: Duration = .milliseconds(400)

    static func scan(_ request: LANScanRequest, progress: @MainActor (Int, [Host]) -> Void) async throws {
        try Task.checkCancellation()
        let interface = request.interface
        guard if_nametoindex(interface.name) == interface.index else { throw Issue.interfaceUnavailable }
        let socket = try EchoSocket(interface: interface)
        defer { close(socket.descriptor) }

        let clock = ContinuousClock()
        for start in stride(from: 0, to: request.targets.count, by: batchSize) {
            try Task.checkCancellation()
            let end = min(start + batchSize, request.targets.count)
            let batch = request.targets[start..<end]
            let remote = batch.filter { $0 != interface.address }
            async let netBIOS = LANDeviceDiscovery.netBIOS(remote.filter(interface.subnet.usableAddresses.contains), on: interface)
            var sentAt: [UInt32: ContinuousClock.Instant] = [:]
            for address in remote {
                if try socket.send(to: address) { sentAt[address] = clock.now }
            }

            var replies: [UInt32: Duration] = [:]
            let deadline = clock.now.advanced(by: echoWindow)
            while !sentAt.isEmpty {
                try Task.checkCancellation()
                for address in try socket.replies() {
                    if let start = sentAt.removeValue(forKey: address) { replies[address] = start.duration(to: clock.now) }
                }
                guard !sentAt.isEmpty, clock.now < deadline else { break }
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(5))))
            }

            let tcpReplies = try await probeTCP(remote.filter { replies[$0] == nil }, port: 443, on: interface)
            // The ICMP socket can still receive replies while the TCP probes are in flight.
            for address in try socket.replies() {
                if let start = sentAt.removeValue(forKey: address) { replies[address] = start.duration(to: clock.now) }
            }
            let announcements = await netBIOS
            let hosts = batch.compactMap { address -> Host? in
                var host = Host(id: address)
                if address == interface.address {
                    host.evidence.insert(.local)
                    host.info.displayName = Foundation.Host.current().localizedName
                    host.info.macAddress = interface.macAddress
                    host.info.ipv6.formUnion(interface.ipv6Addresses)
                }
                if let latency = replies[address] {
                    host.evidence.insert(.echoReply)
                    host.latency = latency
                }
                if let open = tcpReplies[address] {
                    host.evidence.insert(.tcpReply)
                    if open { host.info.webPorts.insert(443) }
                }
                if let info = announcements[address] {
                    host.evidence.insert(.netBIOS)
                    host.info.merge(info)
                }
                return host.evidence.isEmpty ? nil : host
            }
            try Task.checkCancellation()
            await progress(end, hosts)
        }
    }

    static func probeTCP(_ addresses: [UInt32], port: UInt16, on interface: LANScanInterface) async throws -> [UInt32: Bool] {
        var pending: [pollfd] = []
        var targets: [UInt32] = []
        var replies: [UInt32: Bool] = [:]
        defer {
            for probe in pending where probe.fd >= 0 { close(probe.fd) }
        }

        // A connection or a reset on HTTPS confirms a TCP response without sending application data.
        for address in addresses {
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { continue }
            guard configure(fd, for: interface) == 0 else {
                close(fd)
                continue
            }
            let connected = withSocketAddress(address, port: port) { connect(fd, $0, $1) } == 0
            let code = connected ? 0 : errno
            if code == EINPROGRESS {
                pending.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0))
                targets.append(address)
            } else {
                close(fd)
                if code == 0 || code == ECONNREFUSED { replies[address] = code == 0 }
            }
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: tcpWindow)
        var activeCount = pending.count
        while activeCount > 0 {
            try Task.checkCancellation()
            let ready = poll(&pending, nfds_t(pending.count), 0)
            if ready < 0, errno != EINTR { break }
            if ready > 0 {
                for index in pending.indices where pending[index].revents != 0 && pending[index].fd >= 0 {
                    let fd = pending[index].fd
                    var code: Int32 = 0
                    var size = socklen_t(MemoryLayout.size(ofValue: code))
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0, code == 0 || code == ECONNREFUSED {
                        replies[targets[index]] = code == 0
                    }
                    close(fd)
                    pending[index].fd = -1
                    activeCount -= 1
                }
            }
            guard activeCount > 0, clock.now < deadline else { break }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(25))))
        }
        return replies
    }

    private struct EchoSocket {
        let descriptor: Int32
        private let token: [UInt8]
        private let packet: [UInt8]

        init(interface: LANScanInterface) throws {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
            guard fd >= 0 else { throw socketError(errno) }
            guard configure(fd, for: interface) == 0 else {
                let code = errno
                close(fd)
                throw socketError(code)
            }
            descriptor = fd
            let nonce = UInt64.random(in: .min ... .max).bigEndian
            token = withUnsafeBytes(of: nonce, Array.init)

            // ICMP Echo Request with a scan-specific payload to identify its reply.
            var packet: [UInt8] = [8, 0, 0, 0, token[0], token[1], 0, 0] + token
            var sum: UInt32 = 0
            for offset in stride(from: 0, to: packet.count, by: 2) {
                sum += UInt32(packet[offset]) << 8 | UInt32(packet[offset + 1])
            }
            let folded = (sum & 0xffff) + (sum >> 16)
            let checksum = ~UInt16(truncatingIfNeeded: (folded & 0xffff) + (folded >> 16))
            packet[2] = UInt8(checksum >> 8)
            packet[3] = UInt8(truncatingIfNeeded: checksum)
            self.packet = packet
        }

        func send(to address: UInt32) throws -> Bool {
            let sent = withSocketAddress(address) { destination, length in
                packet.withUnsafeBytes { sendto(descriptor, $0.baseAddress, $0.count, 0, destination, length) }
            }
            guard sent == packet.count else {
                let code = errno
                if [EHOSTDOWN, EHOSTUNREACH, ENETUNREACH].contains(code) { return false }
                throw socketError(code)
            }
            return true
        }

        func replies() throws -> [UInt32] {
            var replies: [UInt32] = []
            var packet = [UInt8](repeating: 0, count: 128)
            for _ in 0..<LANScanner.batchSize {
                let length = packet.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
                if length < 0 {
                    let code = errno
                    if code == EWOULDBLOCK { break }
                    if code == EINTR { continue }
                    throw socketError(code)
                }
                guard length >= 20, packet[0] >> 4 == 4 else { continue }
                let headerLength = Int(packet[0] & 0xf) * 4
                let payloadStart = headerLength + 8
                guard headerLength >= 20, length >= payloadStart + token.count,
                      packet[headerLength] == 0, packet[headerLength + 1] == 0,
                      packet[payloadStart..<(payloadStart + token.count)].elementsEqual(token) else { continue }
                let source = packet[12..<16].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                replies.append(source)
            }
            return replies
        }
    }

    static func configure(_ fd: Int32, for interface: LANScanInterface) -> Int32 {
        var index = interface.index
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0,
              withSocketAddress(interface.address, { bind(fd, $0, $1) }) == 0 else { return -1 }
        return fcntl(fd, F_SETFL, O_NONBLOCK)
    }

    static func withSocketAddress<T>(_ address: UInt32, port: UInt16 = 0,
                                             _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var endpoint = sockaddr_in()
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        endpoint.sin_len = UInt8(size)
        endpoint.sin_family = sa_family_t(AF_INET)
        endpoint.sin_port = port.bigEndian
        endpoint.sin_addr.s_addr = address.bigEndian
        return withUnsafePointer(to: &endpoint) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) }
        }
    }

    static func socketError(_ code: Int32) -> Issue {
        switch code {
        case EACCES, EPERM: .accessDenied
        case ENXIO, ENODEV, ENETDOWN, EADDRNOTAVAIL: .interfaceUnavailable
        default: .probeFailed(String(cString: strerror(code)))
        }
    }
}
