import CoreWLAN
import Darwin
import Foundation
import IOKit
import SystemConfiguration

struct LocalNetworkDetails: Identifiable, Sendable {
    struct WiFi: Sendable {
        let poweredOn: Bool
        let transmitRate: Double?
        let protocolName: String?
        let signal: Int?

        var isConnected: Bool { transmitRate != nil || protocolName != nil }

        init(interface: CWInterface) {
            poweredOn = interface.powerOn()
            let rate = poweredOn ? interface.transmitRate() : 0
            transmitRate = rate.isFinite && rate > 0 ? rate : nil
            protocolName = poweredOn ? Self.protocolName(interface.activePHYMode()) : nil
            let rssi = poweredOn ? interface.rssiValue() : 0
            signal = (transmitRate != nil || protocolName != nil) && rssi < 0 ? rssi : nil
        }

        private static func protocolName(_ mode: CWPHYMode) -> String? {
            switch mode {
            case .mode11a: "802.11a"
            case .mode11b: "802.11b"
            case .mode11g: "802.11g"
            case .mode11n: "Wi-Fi 4 (802.11n)"
            case .mode11ac: "Wi-Fi 5 (802.11ac)"
            case .mode11ax: "Wi-Fi 6 (802.11ax)"
            case .mode11be: "Wi-Fi 7 (802.11be)"
            default: nil
            }
        }
    }

    struct Ethernet: Sendable {
        let isConnected: Bool?
        let media: String?
        let linkRate: Double?
        let fullDuplex: Bool?

        init(interface: SCNetworkInterface, linkState: Bool?) {
            var active: Unmanaged<CFDictionary>?
            _ = SCNetworkInterfaceCopyMediaOptions(interface, nil, &active, nil, true)
            let properties = active?.takeRetainedValue() as? [String: Any]
            let subtype = properties?[kSCPropNetEthernetMediaSubType as String] as? String
            let options = properties?[kSCPropNetEthernetMediaOptions as String] as? [String] ?? []
            let activeMedium = subtype.flatMap { ["none", "autoselect"].contains($0.lowercased()) ? nil : $0 }
            isConnected = linkState ?? subtype.map { _ in activeMedium != nil }
            media = isConnected == true ? activeMedium : nil
            linkRate = media.flatMap(Self.megabits)
            if isConnected == true && options.contains("full-duplex") {
                fullDuplex = true
            } else if isConnected == true && options.contains("half-duplex") {
                fullDuplex = false
            } else {
                fullDuplex = nil
            }
        }

        static func megabits(_ subtype: String) -> Double? {
            let text = subtype.lowercased()
            let number = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
            guard let rate = Double(number), rate.isFinite, rate > 0 else { return nil }
            let suffix = text.dropFirst(number.count)
            if suffix.hasPrefix("gbase") { return rate * 1_000 }
            if suffix.hasPrefix("base") { return rate }
            return nil
        }
    }

    enum Link: Sendable {
        case wiFi(WiFi?)
        case ethernet(Ethernet)

        var isConnected: Bool {
            switch self {
            case .wiFi(let wifi): wifi?.isConnected == true
            case .ethernet(let ethernet): ethernet.isConnected == true
            }
        }
    }

    private struct Addresses {
        var ipv4: Set<String> = []
        var ipv6: Set<String> = []
    }

    let id: String
    let name: String
    let link: Link
    let ipv4: [String]
    let ipv6: [String]

    static func read() -> [Self] {
        let wifi = CWWiFiClient.shared()
        let addresses = interfaceAddresses()
        let store = SCDynamicStoreCreate(nil, "MacTern" as CFString, nil, nil)
        let preferred = ["IPv4", "IPv6"].compactMap { family in
            state("State:/Network/Global/\(family)", store: store)?[kSCDynamicStorePropNetPrimaryInterface as String] as? String
        }
        let physicalEthernet = ethernetInterfaces()
        let interfaces = SCNetworkInterfaceCopyAll()
        return (0..<CFArrayGetCount(interfaces)).compactMap { index -> Self? in
            guard let entry = CFArrayGetValueAtIndex(interfaces, index) else { return nil }
            let port = Unmanaged<SCNetworkInterface>.fromOpaque(entry).takeUnretainedValue()
            guard let id = SCNetworkInterfaceGetBSDName(port).map({ $0 as String }),
                  let type = SCNetworkInterfaceGetInterfaceType(port).map({ $0 as String }) else { return nil }
            let link: Link
            if type == (kSCNetworkInterfaceTypeIEEE80211 as String) {
                link = .wiFi(wifi.interface(withName: id).map(WiFi.init))
            } else if type == (kSCNetworkInterfaceTypeEthernet as String), physicalEthernet.contains(id) {
                let linkState = state("State:/Network/Interface/\(id)/Link", store: store)?[kSCPropNetLinkActive as String] as? Bool
                link = .ethernet(Ethernet(interface: port, linkState: linkState))
            } else {
                return nil
            }
            let name = SCNetworkInterfaceGetLocalizedDisplayName(port).map { $0 as String } ?? id
            let ipv6 = addresses[id]?.ipv6.sorted {
                let lhsLocal = $0.hasPrefix("fe80:")
                let rhsLocal = $1.hasPrefix("fe80:")
                return lhsLocal == rhsLocal ? $0 < $1 : !lhsLocal
            } ?? []
            return Self(id: id, name: name, link: link, ipv4: addresses[id]?.ipv4.sorted() ?? [], ipv6: ipv6)
        }.sorted {
            if $0.link.isConnected != $1.link.isConnected { return $0.link.isConnected }
            let lhs = preferred.firstIndex(of: $0.id) ?? Int.max
            let rhs = preferred.firstIndex(of: $1.id) ?? Int.max
            return lhs == rhs ? $0.id.localizedStandardCompare($1.id) == .orderedAscending : lhs < rhs
        }
    }

    private static func state(_ key: String, store: SCDynamicStore?) -> [String: Any]? {
        guard let store else { return nil }
        return SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
    }

    private static func ethernetInterfaces() -> Set<String> {
        Set(ioServices("IOEthernetInterface").compactMap { entry -> String? in
            guard let name = ioProperty(entry, "BSD Name") as? String,
                  name.hasPrefix("en"), Int(name.dropFirst(2)) != nil else { return nil }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            defer { IOObjectRelease(parent) }
            for _ in 0..<24 {
                // Thunderbolt IP and USB gadget interfaces also use en* BSD names.
                if IOObjectConformsTo(parent, "AppleThunderboltIPPort") != 0
                    || IOObjectConformsTo(parent, "IOThunderboltIPPort") != 0
                    || IOObjectConformsTo(parent, "IOUSBDeviceInterface") != 0 {
                    return nil
                }
                if IOObjectConformsTo(parent, "IOPCIDevice") != 0 || IOObjectConformsTo(parent, "IOUSBHostDevice") != 0
                    || IOObjectConformsTo(parent, "IOUSBHostInterface") != 0 || IOObjectConformsTo(parent, "AppleARMIODevice") != 0 {
                    return name
                }
                var provider: io_registry_entry_t = 0
                guard IORegistryEntryGetParentEntry(parent, kIOServicePlane, &provider) == KERN_SUCCESS else { return nil }
                IOObjectRelease(parent)
                parent = provider
            }
            return nil
        })
    }

    private static func interfaceAddresses() -> [String: Addresses] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [:] }
        defer { freeifaddrs(head) }

        var result: [String: Addresses] = [:]
        var next: UnsafeMutablePointer<ifaddrs>? = head
        while let current = next {
            let entry = current.pointee
            next = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let namePointer = entry.ifa_name, let address = entry.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: namePointer)
            let ip = String(cString: host)
            if family == AF_INET {
                result[name, default: Addresses()].ipv4.insert(ip)
            } else {
                result[name, default: Addresses()].ipv6.insert(ip)
            }
        }
        return result
    }
}
