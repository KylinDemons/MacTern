import Foundation

enum IEEERegistryCSV {
    private enum FieldState {
        case start, unquoted, quoted, afterQuote
    }

    static func entries(from data: Data, block: MACVendorRegistry.Block) throws -> [UInt64: String] {
        let header = ["Registry", "Assignment", "Organization Name", "Organization Address"]
        let corruptFile = CocoaError(.fileReadCorruptFile)
        var names: [UInt64: [String]] = [:]
        var state = FieldState.start
        var hasHeader = false
        var row: [String] = []
        var field: [UInt8] = []

        func finishField() throws {
            guard let value = String(bytes: field, encoding: .utf8) else { throw corruptFile }
            row.append(value)
            field.removeAll(keepingCapacity: true)
            state = .start
        }

        func finishRow() throws {
            try finishField()
            if !hasHeader {
                guard row == header else { throw corruptFile }
                hasHeader = true
            } else {
                guard row.count == header.count, row[0] == block.rawValue,
                      let prefix = block.parsePrefix(row[1]) else { throw corruptFile }
                let organization = row[2].split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !organization.isEmpty else { throw corruptFile }
                if names[prefix]?.contains(organization) != true {
                    names[prefix, default: []].append(organization)
                }
            }
            row.removeAll(keepingCapacity: true)
        }

        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let bytes = data.starts(with: bom) ? data.dropFirst(bom.count) : data[...]
        for byte in bytes {
            switch (state, byte) {
            case (.start, 0x22), (.afterQuote, 0x22):
                if state == .afterQuote { field.append(0x22) }
                state = .quoted
            case (.quoted, 0x22):
                state = .afterQuote
            case (.quoted, _):
                field.append(byte)
            case (_, 0x2C):
                try finishField()
            case (_, 0x0A), (_, 0x0D):
                if state != .start || !row.isEmpty { try finishRow() }
            case (.afterQuote, _), (.unquoted, 0x22):
                throw corruptFile
            default:
                field.append(byte)
                state = .unquoted
            }
        }
        guard state != .quoted else { throw corruptFile }
        if state != .start || !row.isEmpty { try finishRow() }
        guard !names.isEmpty else { throw corruptFile }
        return names.mapValues { $0.joined(separator: " / ") }
    }
}
