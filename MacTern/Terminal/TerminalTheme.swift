import AppKit

struct TerminalTheme: Decodable, Equatable, Identifiable {
    enum Appearance: String, Codable {
        case light, dark
    }

    let id: String
    let name: String
    let appearance: Appearance
    let background: TerminalColor
    let foreground: TerminalColor
    let cursor: TerminalColor
    let cursorText: TerminalColor
    let selection: TerminalColor
    let selectionText: TerminalColor
    let ansi: [TerminalColor]

    static let defaultLight = Self(
        id: "mactern-light", name: "MacTern Light", appearance: .light,
        background: .init(0xFAFBFC), foreground: .init(0x222B35),
        cursor: .init(0x222B35), cursorText: .init(0xFAFBFC),
        selection: .init(0xD8E8FA), selectionText: .init(0x222B35),
        ansi: [0x222B35, 0xB52628, 0x226830, 0x805600, 0x245DAC, 0x8E328A, 0x176B77, 0x63707F,
               0x555F6D, 0x9E1E20, 0x165925, 0x694700, 0x174B92, 0x752473, 0x105963, 0x303C4B].map(TerminalColor.init)
    )

    static let defaultDark = Self(
        id: "mactern-dark", name: "MacTern Dark", appearance: .dark,
        background: .init(0x111419), foreground: .init(0xE0E8F0),
        cursor: .init(0xE0E8F0), cursorText: .init(0x111419),
        selection: .init(0x00A6B2), selectionText: .init(0x000000),
        ansi: [0x000000, 0xC23621, 0x25BC24, 0xADAD27, 0x492EE1, 0xD338D3, 0x33BBC8, 0xCBCCCD,
               0x818383, 0xFC391F, 0x31E722, 0xEAEC23, 0x5833FF, 0xF935F8, 0x14F0F0, 0xE9EBEB].map(TerminalColor.init)
    )

    static let catalog: [Self] = {
        let defaults = [defaultLight, defaultDark]
        guard let url = Bundle.main.url(forResource: "TerminalThemes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let presets = try? JSONDecoder().decode([Self].self, from: data) else { return defaults }

        var ids = Set(defaults.map(\.id))
        return defaults + presets.filter { $0.ansi.count == 16 && ids.insert($0.id).inserted }
    }()

    static func preset(id: String, for appearance: Appearance) -> Self {
        catalog.first { $0.id == id && $0.appearance == appearance }
            ?? (appearance == .light ? defaultLight : defaultDark)
    }
}

struct TerminalColor: Decodable, Equatable {
    private let rgb: UInt32

    init(_ rgb: UInt32) {
        self.rgb = rgb
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let hex = try container.decode(String.self)
        let digits = hex.dropFirst()
        guard hex.hasPrefix("#"), digits.count == 6, digits.allSatisfy(\.isHexDigit),
              let rgb = UInt32(digits, radix: 16) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected a #RRGGBB color")
        }
        self.rgb = rgb
    }

    var red: UInt8 { UInt8(truncatingIfNeeded: rgb >> 16) }
    var green: UInt8 { UInt8(truncatingIfNeeded: rgb >> 8) }
    var blue: UInt8 { UInt8(truncatingIfNeeded: rgb) }

    var nativeColor: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}
