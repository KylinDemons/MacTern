import Foundation
import Network

struct MACAddress: Hashable {
    enum Kind {
        case unicast, multicast, broadcast

        var label: LocalizedStringResource {
            switch self {
            case .unicast: "Unicast"
            case .multicast: "Multicast"
            case .broadcast: "Broadcast"
            }
        }
    }

    enum SLAPQuadrant {
        case administrative, extendedLocal, reserved, standardAssigned

        var label: LocalizedStringResource {
            switch self {
            case .administrative: "Administratively Assigned (AAI)"
            case .extendedLocal: "Extended Local (ELI)"
            case .reserved: "Reserved SLAP Quadrant"
            case .standardAssigned: "Standard Assigned (SAI)"
            }
        }
    }

    private static let broadcastValue: UInt64 = 0xFFFF_FFFF_FFFF
    private static let groupBit: UInt64 = 1 << 40
    private let value: UInt64

    private init(value: UInt64) {
        self.value = value
    }

    init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator = text.first(where: { $0 == ":" || $0 == "-" || $0 == "." })
        let digits: String
        if let separator {
            let groups = text.split(separator: separator, omittingEmptySubsequences: false)
            let width = separator == "." ? 4 : 2
            guard groups.count == 12 / width, groups.allSatisfy({ $0.utf8.count == width }) else { return nil }
            digits = groups.joined()
        } else {
            digits = text
        }
        guard digits.utf8.count == 12, digits.utf8.allSatisfy(Self.isHexDigit),
              let value = UInt64(digits, radix: 16) else { return nil }
        self.init(value: value)
    }

    init?(bytes: [UInt8]) {
        guard bytes.count == 6 else { return nil }
        self.init(value: bytes.reduce(0) { ($0 << 8) | UInt64($1) })
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    var bytes: [UInt8] {
        (0..<6).map { UInt8(truncatingIfNeeded: value >> ((5 - $0) * 8)) }
    }

    var formatted: String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    var storageKey: String { formatted.lowercased() }
    var isNull: Bool { value == 0 }
    var isLocal: Bool { value & (2 << 40) != 0 }

    var kind: Kind {
        if value == Self.broadcastValue { return .broadcast }
        return value & Self.groupBit == 0 ? .unicast : .multicast
    }

    var slapQuadrant: SLAPQuadrant? {
        guard kind != .broadcast, isLocal else { return nil }
        // RFC 9542, section 2.1.1. SLAP is optional and this decodes the address bits.
        switch (value >> 40) & 0x0C {
        case 0x00: return .administrative
        case 0x04: return .reserved
        case 0x08: return .extendedLocal
        default: return .standardAssigned
        }
    }

    var individualAddress: MACAddress { MACAddress(value: value & ~Self.groupBit) }

    func prefix(_ length: Int) -> UInt64 { value >> (48 - length) }

    func formattedPrefix(_ length: Int) -> String {
        "\(MACAddress(value: prefix(length) << (48 - length)).formatted)/\(length)"
    }

    func steppingByte(_ index: Int, by delta: Int) -> MACAddress {
        let shift = (5 - index) * 8
        let byte = Int((value >> shift) & 0xFF)
        let updatedByte = UInt64(UInt8(truncatingIfNeeded: byte + delta)) << shift
        return MACAddress(value: (value & ~(0xFF << shift)) | updatedByte)
    }

    var linkLocalAddress: String? {
        guard kind == .unicast, !isNull else { return nil }
        let octets = bytes
        let interfaceID: [UInt8] = [octets[0] ^ 2, octets[1], octets[2], 0xFF, 0xFE, octets[3], octets[4], octets[5]]
        let prefix: [UInt8] = [0xFE, 0x80, 0, 0, 0, 0, 0, 0]
        return IPv6Address(Data(prefix + interfaceID))?.debugDescription
    }

    var knownUse: LocalizedStringResource? {
        switch value {
        case 0: "Null Address"
        case Self.broadcastValue: "Ethernet Broadcast"
        case 0x0000_5E00_5300...0x0000_5E00_53FF,
             0x0100_5E90_1000...0x0100_5E90_10FF: "Documentation Address"
        case 0x0000_5E00_0101...0x0000_5E00_01FF: "VRRP for IPv4"
        case 0x0000_5E00_0201...0x0000_5E00_02FF: "VRRP for IPv6"
        case 0x0180_C200_0000: "Spanning Tree / Bridge Group"
        case 0x0180_C200_0001: "Ethernet MAC Control (Pause)"
        case 0x0180_C200_0002: "Ethernet Slow Protocols (including LACP)"
        case 0x0180_C200_0003: "802.1X / Nearest Non-TPMR Bridge"
        case 0x0180_C200_000E: "LLDP / Nearest Bridge"
        case 0x0180_C200_0000...0x0180_C200_000F: "IEEE 802.1 Link-Local Control"
        case 0x0100_5E80_0000...0x0100_5E8F_FFFF: "MPLS Multicast"
        case 0x0100_5E00_00FB, 0x3333_0000_00FB: "mDNS Multicast Mapping"
        case 0x0100_5E7F_FFFA, 0x3333_0000_000C: "SSDP Multicast Mapping"
        case 0x3333_FF00_0000...0x3333_FFFF_FFFF: "Solicited-Node Multicast Mapping"
        default: nil
        }
    }

    var multicastMapping: String? {
        switch value {
        case 0x0100_5E00_0000...0x0100_5E7F_FFFF:
            // RFC 1112 maps only the low 23 bits, leaving 32 possible IPv4 groups.
            let octets = bytes
            let sample = "224.\(octets[3]).\(octets[4]).\(octets[5])"
            return String(localized: "IPv4 multicast · \(sample) and 31 other groups")
        case 0x3333_0000_0000...0x3333_FFFF_FFFF:
            // RFC 2464 maps the last 32 bits of any IPv6 multicast destination.
            let suffix = String(format: "%04x:%04x", UInt16(truncatingIfNeeded: value >> 16),
                                UInt16(truncatingIfNeeded: value))
            return String(localized: "IPv6 multicast · ends in \(suffix)")
        case 0x0180_C200_0000...0x0180_C200_000F:
            return String(localized: "IEEE 802.1 Link-Local Control")
        default:
            return nil
        }
    }
}
