import Foundation
import Network

struct IPv6ULAPrefix {
    private let networkBits: UInt64

    init() {
        // RFC 4193 puts a randomly generated 40-bit Global ID after the locally assigned fd octet.
        let globalID = UInt64.random(in: 0..<(UInt64(1) << 40))
        networkBits = (UInt64(0xfd) << 56) | (globalID << 16)
    }

    var cidr: String { "\(address(subnetID: 0))/48" }
    var firstSubnet: String { "\(address(subnetID: 0))/64" }
    var lastSubnet: String { "\(address(subnetID: .max))/64" }

    private func address(subnetID: UInt16) -> String {
        let subnetBits = networkBits | UInt64(subnetID)
        var bytes = withUnsafeBytes(of: subnetBits.bigEndian) { Data($0) }
        bytes.append(Data(count: MemoryLayout<UInt64>.size))
        // Two UInt64 values always provide the 16 bytes required by IPv6Address.
        return IPv6Address(bytes)!.debugDescription
    }
}
