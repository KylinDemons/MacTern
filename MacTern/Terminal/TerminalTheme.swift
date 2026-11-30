import AppKit
import SwiftTerm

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
        ansi: SwiftTerm.Color.terminalAppColors.map(TerminalColor.init)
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

    func apply(to view: TerminalView) {
        view.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        view.nativeBackgroundColor = background.nativeColor.withAlphaComponent(view.backgroundOpacity)
        view.nativeForegroundColor = foreground.nativeColor
        view.caretColor = cursor.nativeColor
        view.caretTextColor = cursorText.nativeColor
        view.selectedTextBackgroundColor = selection.nativeColor
        view.selectedTextForegroundColor = selectionText.nativeColor
        view.installColors(ansi.map(\.terminalColor))
    }
}

struct TerminalColor: Decodable, Equatable {
    private let rgb: UInt32

    init(_ rgb: UInt32) {
        self.rgb = rgb
    }

    init(_ color: SwiftTerm.Color) {
        rgb = UInt32(color.red >> 8) << 16 | UInt32(color.green >> 8) << 8 | UInt32(color.blue >> 8)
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

    private var red: UInt8 { UInt8(truncatingIfNeeded: rgb >> 16) }
    private var green: UInt8 { UInt8(truncatingIfNeeded: rgb >> 8) }
    private var blue: UInt8 { UInt8(truncatingIfNeeded: rgb) }

    var nativeColor: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }

    var terminalColor: SwiftTerm.Color {
        SwiftTerm.Color(red8: UInt16(red), green8: UInt16(green), blue8: UInt16(blue))
    }
}
