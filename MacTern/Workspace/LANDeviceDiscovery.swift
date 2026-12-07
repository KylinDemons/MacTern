import Darwin
import Foundation

struct LANDeviceInfo: Sendable {
    struct BonjourService: Hashable, Sendable {
        let name: String
        let type: String
        let port: UInt16
    }

    struct UPnPService: Hashable, Sendable {
        let location: URL
        let server: String?
    }

    var displayName: String?
    var dnsName: String?
    var llmnrName: String?
    var netBIOSName: String?
    var snmpName: String?
    var workgroup: String?
    var macAddress: String?
    var manufacturer: String?
    var upnpName: String?
    var upnpManufacturer: String?
    var ipv6: Set<String> = []
    var mdnsNames: Set<String> = []
    var bonjour: Set<BonjourService> = []
    var upnp: Set<UPnPService> = []
    var webPorts: Set<UInt16> = []

    var name: String? {
        displayName ?? mdnsNames.sorted().first ?? netBIOSName ?? llmnrName ?? dnsName ?? upnpName
    }

    mutating func merge(_ other: Self) {
        displayName = other.displayName ?? displayName
        dnsName = other.dnsName ?? dnsName
        llmnrName = other.llmnrName ?? llmnrName
        netBIOSName = other.netBIOSName ?? netBIOSName
        snmpName = other.snmpName ?? snmpName
        workgroup = other.workgroup ?? workgroup
        macAddress = other.macAddress ?? macAddress
        manufacturer = other.manufacturer ?? manufacturer
        upnpName = other.upnpName ?? upnpName
        upnpManufacturer = other.upnpManufacturer ?? upnpManufacturer
        ipv6.formUnion(other.ipv6)
        mdnsNames.formUnion(other.mdnsNames)
        bonjour.formUnion(other.bonjour)
        upnp.formUnion(other.upnp)
        webPorts.formUnion(other.webPorts)
    }
}

enum LANDeviceDiscovery {
    private struct Datagram {
        let address: UInt32
        let bytes: [UInt8]
    }

    static func advertisedHosts(_ request: LANScanRequest) async -> [LANScanner.Host] {
        let targets = Set(request.targets)
        async let bonjour = LANBonjour.browse(interface: request.interface, targets: targets)
        async let upnp = ssdp(on: request.interface, targets: targets)
        let (bonjourHosts, upnpHosts) = await (bonjour, upnp)
        return Set(bonjourHosts.keys).union(upnpHosts.keys).sorted().map { address in
            var host = LANScanner.Host(id: address)
            if let info = bonjourHosts[address] {
                host.evidence.insert(.bonjour)
                host.info.merge(info)
            }
            if let services = upnpHosts[address] {
                host.evidence.insert(.upnp)
                host.info.upnp.formUnion(services)
            }
            return host
        }
    }

    static func details(for host: LANScanner.Host, on interface: LANScanInterface) async -> LANDeviceInfo {
        let address = host.id
        async let names = LANBonjour.reverse(address, on: interface)
        async let llmnr = llmnrName(for: address, on: interface)
        async let http = LANScanner.probeTCP([address], port: 80, on: interface)
        async let https = LANScanner.probeTCP([address], port: 443, on: interface)
        async let product = LANUPnPDescription.read(from: host.info.upnp)
        var info = await names
        info.llmnrName = await llmnr
        if (try? await http)?[address] == true { info.webPorts.insert(80) }
        if (try? await https)?[address] == true { info.webPorts.insert(443) }
        if let product = await product {
            info.upnpName = product.name
            info.upnpManufacturer = product.manufacturer
        }
        return info
    }

    static func netBIOS(_ addresses: [UInt32], on interface: LANScanInterface) async -> [UInt32: LANDeviceInfo] {
        guard !addresses.isEmpty else { return [:] }
        let identifier = UInt16.random(in: .min ... .max)
        // The wildcard name is “*” padded with zero bytes, encoded as pairs A–P.
        let wildcard: [UInt8] = [32, 67, 75] + Array(repeating: 65, count: 30) + [0]
        let question = LANDNS.header(identifier) + wildcard + [0, 0x21, 0, 1]
        let targets = Set(addresses)
        let replies = await exchange(question, destinations: addresses, port: 137, on: interface, window: .milliseconds(475))
        var devices: [UInt32: LANDeviceInfo] = [:]
        for reply in replies where targets.contains(reply.address) {
            if let info = nodeStatus(reply.bytes, identifier: identifier) { devices[reply.address] = info }
        }
        return devices
    }

    static func nodeStatus(_ packet: [UInt8], identifier: UInt16) -> LANDeviceInfo? {
        guard let record = LANDNS.answers(packet, identifier: identifier, type: 0x21).first,
              let names = record.first else { return nil }
        let namesEnd = 1 + Int(names) * 18
        guard record.count >= namesEnd + 6 else { return nil }
        var info = LANDeviceInfo()
        var fileServer: String?
        for offset in stride(from: 1, to: namesEnd, by: 18) {
            let label = text(String(decoding: record[offset..<(offset + 15)], as: UTF8.self))
            let suffix = record[offset + 15]
            let group = record[offset + 16] & 0x80 != 0
            if suffix == 0, group { info.workgroup = info.workgroup ?? label }
            if suffix == 0, !group { info.netBIOSName = info.netBIOSName ?? label }
            if suffix == 0x20, !group { fileServer = fileServer ?? label }
        }
        info.netBIOSName = info.netBIOSName ?? fileServer
        info.macAddress = formatMAC(Array(record[namesEnd..<(namesEnd + 6)]))
        return info
    }

    static func snmpName(for address: UInt32, community: String, on interface: LANScanInterface) async -> String? {
        guard let query = LANSNMP(community: community) else { return nil }
        let replies = await exchange(query.request, destinations: [address], port: 161, on: interface, window: .milliseconds(900))
        return replies.lazy.filter { $0.address == address }.compactMap { query.name(from: $0.bytes) }.first
    }

    private static func llmnrName(for address: UInt32, on interface: LANScanInterface) async -> String? {
        guard interface.subnet.usableAddresses.contains(address) else { return nil }
        let identifier = UInt16.random(in: .min ... .max)
        let question = LANDNS.header(identifier) + LANDNS.encodeName(LANDNS.reverseName(address)) + [0, 12, 0, 1]
        let replies = await exchange(question, destinations: [address], port: 5355, on: interface, window: .milliseconds(450))
        for reply in replies where reply.address == address {
            if let answer = LANDNS.pointerAnswer(reply.bytes, identifier: identifier) { return answer }
        }
        return nil
    }

    private static func ssdp(on interface: LANScanInterface, targets: Set<UInt32>) async -> [UInt32: Set<LANDeviceInfo.UPnPService>] {
        let query = ["M-SEARCH * HTTP/1.1", "HOST: 239.255.255.250:1900", "MAN: \"ssdp:discover\"",
                     "MX: 1", "ST: upnp:rootdevice", "", ""].joined(separator: "\r\n")
        let replies = await exchange(Array(query.utf8), destinations: [0xeffffffa], port: 1900, on: interface,
                                     window: .milliseconds(1300), multicast: true)
        var devices: [UInt32: Set<LANDeviceInfo.UPnPService>] = [:]
        for reply in replies where targets.contains(reply.address) {
            if let service = upnpService(reply.bytes, sender: reply.address) {
                devices[reply.address, default: []].insert(service)
            }
        }
        return devices
    }

    static func upnpService(_ bytes: [UInt8], sender: UInt32) -> LANDeviceInfo.UPnPService? {
        let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let status = lines.first?.split(separator: " "), status.first?.hasPrefix("HTTP/1.") == true,
              status.dropFirst().first == "200" else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { headers[pair[0].lowercased()] = text(String(pair[1]), limit: 1024) }
        }
        guard let location = headers["location"], let url = URL(string: location),
              url.scheme == "http" || url.scheme == "https", url.user == nil, url.password == nil,
              url.host.flatMap(IPv4Subnet.parseAddress) == sender else { return nil }
        return .init(location: url, server: headers["server"])
    }

    private static func exchange(_ query: [UInt8], destinations: [UInt32], port: UInt16, on interface: LANScanInterface,
                                 window: Duration, multicast: Bool = false) async -> [Datagram] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        guard LANScanner.configure(fd, for: interface) == 0 else { return [] }
        if multicast {
            var source = in_addr(s_addr: interface.address.bigEndian)
            guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &source, socklen_t(MemoryLayout.size(ofValue: source))) == 0 else { return [] }
        }
        var sent = false
        for address in destinations {
            if Task.isCancelled { return [] }
            if send(query, to: address, port: port, fd: fd) == query.count { sent = true }
        }
        guard sent else { return [] }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: window)
        var responses: [Datagram] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !Task.isCancelled {
            for _ in 0..<64 {
                var sender = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { source in
                        buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, source, &length) }
                    }
                }
                guard count > 0 else { break }
                if sender.sin_family == AF_INET, multicast || UInt16(bigEndian: sender.sin_port) == port {
                    responses.append(Datagram(address: UInt32(bigEndian: sender.sin_addr.s_addr), bytes: Array(buffer.prefix(count))))
                }
                if responses.count >= 256 { return responses }
            }
            guard clock.now < deadline else { break }
            try? await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(25))))
        }
        return responses
    }

    static func wake(_ mac: String, on interface: LANScanInterface) throws {
        guard let packet = wakePacket(mac), let broadcast = interface.subnet.broadcastAddress.flatMap(IPv4Subnet.parseAddress) else {
            throw LANScanner.Issue.invalidRange
        }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw LANScanner.socketError(errno) }
        defer { close(fd) }
        var yes: Int32 = 1
        guard LANScanner.configure(fd, for: interface) == 0,
              setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              send(packet, to: broadcast, port: 9, fd: fd) == packet.count else { throw LANScanner.socketError(errno) }
    }

    static func wakePacket(_ mac: String) -> [UInt8]? {
        guard let valid = validMAC(mac) else { return nil }
        let bytes = valid.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        return Array(repeating: UInt8.max, count: 6) + (0..<16).flatMap { _ in bytes }
    }

    private static func send(_ bytes: [UInt8], to address: UInt32, port: UInt16, fd: Int32) -> Int {
        LANScanner.withSocketAddress(address, port: port) { target, length in
            bytes.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, target, length) }
        }
    }

    static func validMAC(_ value: String) -> String? {
        guard let address = MACAddress(value), address.kind == .unicast, !address.isNull else { return nil }
        return address.storageKey
    }

    static func formatMAC(_ bytes: [UInt8]) -> String? {
        guard let address = MACAddress(bytes: bytes), address.kind == .unicast, !address.isNull else { return nil }
        return address.storageKey
    }

    static func numericAddress(_ address: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: host)
    }

    static func text(_ value: String, limit: Int = 255) -> String? {
        let cleaned = value.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(limit))
    }
}

enum LANDNS {
    static func reverseName(_ address: UInt32) -> String {
        IPv4Subnet.formatAddress(address).split(separator: ".").reversed().joined(separator: ".") + ".in-addr.arpa."
    }

    static func header(_ identifier: UInt16) -> [UInt8] {
        [UInt8(identifier >> 8), UInt8(truncatingIfNeeded: identifier), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]
    }

    static func encodeName(_ name: String) -> [UInt8] {
        name.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + $0.utf8 } + [0]
    }

    static func decodedName(_ bytes: [UInt8], offset: Int = 0) -> String? {
        var cursor = offset
        return readName(bytes, cursor: &cursor)
    }

    static func pointerAnswer(_ bytes: [UInt8], identifier: UInt16) -> String? {
        for record in records(bytes, identifier: identifier, type: 12) {
            var cursor = record.lowerBound
            if let name = readName(bytes, cursor: &cursor), cursor == record.upperBound { return name }
        }
        return nil
    }

    static func answers(_ bytes: [UInt8], identifier: UInt16, type: UInt16) -> [[UInt8]] {
        records(bytes, identifier: identifier, type: type).map { Array(bytes[$0]) }
    }

    private static func records(_ bytes: [UInt8], identifier: UInt16, type: UInt16) -> [Range<Int>] {
        guard bytes.count >= 12, word(bytes, 0) == identifier, bytes[2] & 0x80 != 0, bytes[3] & 0x0f == 0 else { return [] }
        var cursor = 12
        for _ in 0..<word(bytes, 4) {
            guard readName(bytes, cursor: &cursor) != nil, cursor + 4 <= bytes.count else { return [] }
            cursor += 4
        }
        var records: [Range<Int>] = []
        for _ in 0..<word(bytes, 6) {
            guard readName(bytes, cursor: &cursor) != nil, cursor + 10 <= bytes.count else { return records }
            let start = cursor + 10
            let end = start + Int(word(bytes, cursor + 8))
            guard end <= bytes.count else { return records }
            if word(bytes, cursor) == type, word(bytes, cursor + 2) == 1 { records.append(start..<end) }
            cursor = end
        }
        return records
    }

    private static func word(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private static func readName(_ bytes: [UInt8], cursor: inout Int) -> String? {
        var position = cursor
        var jumped = false
        var labels: [String] = []
        for _ in 0..<128 {
            guard bytes.indices.contains(position) else { return nil }
            let length = Int(bytes[position])
            if length == 0 {
                if !jumped { cursor = position + 1 }
                return labels.joined(separator: ".") + "."
            }
            if length & 0xc0 == 0xc0 {
                guard position + 1 < bytes.count else { return nil }
                let next = (length & 0x3f) << 8 | Int(bytes[position + 1])
                guard next < position else { return nil }
                if !jumped { cursor = position + 2 }
                jumped = true
                position = next
            } else {
                guard length <= 63, position + length < bytes.count else { return nil }
                let end = position + length + 1
                guard let label = LANDeviceDiscovery.text(String(decoding: bytes[(position + 1)..<end], as: UTF8.self)) else { return nil }
                labels.append(label)
                position = end
            }
        }
        return nil
    }
}
