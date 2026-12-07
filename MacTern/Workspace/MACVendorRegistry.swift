import Foundation

struct MACVendorRegistry: Codable, Sendable {
    enum Block: String, CaseIterable, Codable, Sendable {
        case large = "MA-L"
        case medium = "MA-M"
        case small = "MA-S"
        case individual = "IAB"
        case company = "CID"

        var length: Int {
            switch self {
            case .large, .company: 24
            case .medium: 28
            case .small, .individual: 36
            }
        }

        var downloadURL: URL {
            let path = switch self {
            case .large: "oui/oui.csv"
            case .medium: "oui28/mam.csv"
            case .small: "oui36/oui36.csv"
            case .individual: "iab/iab.csv"
            case .company: "cid/cid.csv"
            }
            return URL(string: "https://standards-oui.ieee.org/\(path)")!
        }

        func parsePrefix(_ text: String) -> UInt64? {
            guard text.utf8.count == length / 4, text.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { return nil }
            return UInt64(text, radix: 16)
        }
    }

    struct Registration {
        let organization: String
        let block: Block
        let prefix: String
    }

    private let entries: [Block: [UInt64: String]]

    var count: Int { entries.values.reduce(0) { $0 + $1.count } }

    init(entries: [Block: [UInt64: String]]) throws {
        guard Block.allCases.allSatisfy({ entries[$0]?.isEmpty == false }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.entries = entries
    }

    init(data: Data) throws {
        var entries: [Block: [UInt64: String]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3, let block = Block(rawValue: String(fields[0])),
                  let prefix = block.parsePrefix(String(fields[1])) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            entries[block, default: [:]][prefix] = String(fields[2])
        }
        try self.init(entries: entries)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(entries: container.decode([Block: [UInt64: String]].self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entries)
    }

    static func supportsLookup(for address: MACAddress) -> Bool {
        address.kind != .broadcast && (!address.isLocal || address.slapQuadrant == .extendedLocal)
    }

    func registration(for address: MACAddress) -> Registration? {
        guard Self.supportsLookup(for: address) else { return nil }
        let base = address.individualAddress
        // More specific allocations come before their enclosing IEEE prefixes.
        let blocks: [Block] = address.isLocal ? [.company] : [.small, .individual, .medium, .large]
        for block in blocks {
            if let organization = entries[block]?[base.prefix(block.length)] {
                return Registration(organization: organization, block: block, prefix: base.formattedPrefix(block.length))
            }
        }
        return nil
    }
}
