import Darwin
import Foundation

struct IPv4Subnet: Sendable {
    private enum InputError: LocalizedError {
        case invalidAddress, invalidPrefix, invalidSubnetMask, duplicatePrefix

        var errorDescription: String? {
            switch self {
            case .invalidAddress: String(localized: "Enter a valid IPv4 address, such as 192.168.1.42.")
            case .invalidPrefix: String(localized: "Enter a CIDR prefix from /0 to /32 or a subnet mask in its own field.")
            case .invalidSubnetMask: String(localized: "Enter a valid contiguous subnet mask, such as 255.255.255.0.")
            case .duplicatePrefix: String(localized: "Leave the subnet mask field empty when the IPv4 address includes a CIDR prefix.")
            }
        }
    }

    let prefixLength: Int
    private let mask: UInt32
    private let network: UInt32

    init(address: String, prefixOrMask: String) throws {
        let parts = address.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let addressText = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let addressValue = Self.parseAddress(addressText) else { throw InputError.invalidAddress }

        let subnet = prefixOrMask.trimmingCharacters(in: .whitespacesAndNewlines)
        if parts.count == 2 {
            guard subnet.isEmpty else { throw InputError.duplicatePrefix }
            prefixLength = try Self.parsePrefix(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
        } else if subnet.contains(".") {
            guard let subnetMask = Self.parseAddress(subnet),
                  subnetMask == Self.mask(for: subnetMask.nonzeroBitCount) else {
                throw InputError.invalidSubnetMask
            }
            prefixLength = subnetMask.nonzeroBitCount
        } else {
            let prefix = subnet.hasPrefix("/") ? String(subnet.dropFirst()) : subnet
            prefixLength = try Self.parsePrefix(prefix)
        }

        mask = Self.mask(for: prefixLength)
        network = addressValue & mask
    }

    var networkAddress: String { Self.formatAddress(network) }
    var cidr: String { "\(networkAddress)/\(prefixLength)" }
    var subnetMask: String { Self.formatAddress(mask) }
    var wildcardMask: String { Self.formatAddress(~mask) }
    var broadcastAddress: String? { reservesEndpoints ? Self.formatAddress(lastAddress) : nil }
    var firstUsableAddress: String { Self.formatAddress(usableAddresses.lowerBound) }
    var lastUsableAddress: String { Self.formatAddress(usableAddresses.upperBound) }
    var usableAddresses: ClosedRange<UInt32> {
        reservesEndpoints ? (network + 1)...(lastAddress - 1) : network...lastAddress
    }
    var addressCount: UInt64 { UInt64(1) << (32 - prefixLength) }
    var usableHostCount: UInt64 { reservesEndpoints ? addressCount - 2 : addressCount }

    // A /31 point-to-point link uses both endpoints (RFC 3021). A /32 is a single host route.
    private var reservesEndpoints: Bool { prefixLength < 31 }
    private var lastAddress: UInt32 { network | ~mask }

    private static func mask(for prefix: Int) -> UInt32 {
        UInt32.max << (32 - prefix)
    }

    private static func parsePrefix(_ text: String) throws -> Int {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let prefix = Int(text), (0...32).contains(prefix) else {
            throw InputError.invalidPrefix
        }
        return prefix
    }

    static func parseAddress(_ text: String) -> UInt32? {
        var address = in_addr()
        guard !text.utf8.contains(0), inet_pton(AF_INET, text, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    static func formatAddress(_ value: UInt32) -> String {
        stride(from: 24, through: 0, by: -8)
            .map { String(UInt8(truncatingIfNeeded: value >> $0)) }
            .joined(separator: ".")
    }
}
