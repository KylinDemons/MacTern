import Foundation

struct LANSNMP {
    private static let sysName: [UInt8] = [43, 6, 1, 2, 1, 1, 5, 0]
    private let id: [UInt8]
    private let community: [UInt8]

    init?(community: String) {
        let bytes = Array(community.utf8)
        guard !bytes.isEmpty, bytes.count <= 64 else { return nil }
        let identifier = UInt32.random(in: 0x01000000...0x7fffffff).bigEndian
        id = withUnsafeBytes(of: identifier, Array.init)
        self.community = bytes
    }

    var request: [UInt8] {
        let binding = Self.field(0x30, Self.field(6, Self.sysName) + Self.field(5, []))
        let pdu = Self.field(2, id) + Self.field(2, [0]) + Self.field(2, [0]) + Self.field(0x30, binding)
        return Self.field(0x30, Self.field(2, [1]) + Self.field(4, community) + Self.field(0xa0, pdu))
    }

    func name(from response: [UInt8]) -> String? {
        var message = Reader(response[...])
        guard let frame = message.read(0x30) else { return nil }
        var envelope = Reader(frame)
        guard envelope.read(2)?.elementsEqual([1]) == true,
              envelope.read(4)?.elementsEqual(community) == true,
              let body = envelope.read(0xa2) else { return nil }
        var pdu = Reader(body)
        guard pdu.read(2)?.elementsEqual(id) == true,
              pdu.read(2)?.elementsEqual([0]) == true,
              pdu.read(2)?.elementsEqual([0]) == true,
              let sequence = pdu.read(0x30) else { return nil }
        var list = Reader(sequence)
        guard let item = list.read(0x30) else { return nil }
        var binding = Reader(item)
        guard binding.read(6)?.elementsEqual(Self.sysName) == true, let name = binding.read(4) else { return nil }
        return LANDeviceDiscovery.text(String(decoding: name, as: UTF8.self))
    }

    private static func field(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
        // All request fields are under 128 bytes with the supported community length.
        [type, UInt8(body.count)] + body
    }

    private struct Reader {
        var bytes: ArraySlice<UInt8>

        init(_ bytes: ArraySlice<UInt8>) { self.bytes = bytes }

        mutating func read(_ type: UInt8) -> ArraySlice<UInt8>? {
            guard bytes.popFirst() == type, let first = bytes.popFirst() else { return nil }
            var length = Int(first)
            if first & 0x80 != 0 {
                let lengthBytes = length & 0x7f
                guard (1...2).contains(lengthBytes), bytes.count >= lengthBytes else { return nil }
                length = bytes.prefix(lengthBytes).reduce(0) { ($0 << 8) | Int($1) }
                bytes = bytes.dropFirst(lengthBytes)
            }
            guard bytes.count >= length else { return nil }
            let value = bytes.prefix(length)
            bytes = bytes.dropFirst(length)
            return value
        }
    }
}
