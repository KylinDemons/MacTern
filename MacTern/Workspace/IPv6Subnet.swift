import Foundation
import Network

struct IPv6Subnet {
    private enum InputError: LocalizedError {
        case invalidAddress, invalidPrefix, duplicatePrefix

        var errorDescription: String? {
            switch self {
            case .invalidAddress: String(localized: "Enter a valid IPv6 address, such as 2001:db8::42.")
            case .invalidPrefix: String(localized: "Enter an IPv6 CIDR prefix from /0 to /128.")
            case .duplicatePrefix: String(localized: "Leave the second field empty when the IPv6 address includes a CIDR prefix.")
            }
        }
    }

    private let prefixLength: Int
    private let network: IPv6Address
    private let last: IPv6Address

    init(address: String, prefix: String) throws {
        let parts = address.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let addressText = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addressText.utf8.contains(0), !addressText.contains("%"),
              let address = IPv6Address(addressText) else { throw InputError.invalidAddress }

        let prefixField = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixText: Substring
        if parts.count == 2 {
            guard prefixField.isEmpty else { throw InputError.duplicatePrefix }
            prefixText = Substring(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            prefixText = prefixField.hasPrefix("/") ? prefixField.dropFirst() : prefixField[...]
        }

        guard !prefixText.isEmpty, prefixText.utf8.allSatisfy({ (48...57).contains($0) }),
              let length = Int(prefixText), (0...128).contains(length) else {
            throw InputError.invalidPrefix
        }

        let bytes = address.rawValue
        let mask = (0..<bytes.count).map { index in
            let prefixBits = min(8, max(0, length - index * 8))
            return UInt8.max << (8 - prefixBits)
        }
        guard let network = IPv6Address(Data(zip(bytes, mask).map { byte, maskByte in byte & maskByte })),
              let last = IPv6Address(Data(zip(bytes, mask).map { byte, maskByte in byte | ~maskByte })) else {
            throw InputError.invalidAddress
        }
        self.prefixLength = length
        self.network = network
        self.last = last
    }

    var cidr: String { "\(firstAddress)/\(prefixLength)" }
    var firstAddress: String { network.debugDescription }
    var lastAddress: String { last.debugDescription }

    var addressCount: String {
        // Store decimal digits from least to most significant so even 2^128 is exact.
        var digits = [1]
        for _ in prefixLength..<128 {
            var carry = 0
            for index in digits.indices {
                let doubled = digits[index] * 2 + carry
                digits[index] = doubled % 10
                carry = doubled / 10
            }
            if carry != 0 { digits.append(carry) }
        }
        return digits.reversed().map { String($0) }.joined()
    }
}
