import AppKit
import CoreText
import SwiftUI

@MainActor
final class AtomFileIcons {
    struct Icon {
        let image: NSImage
        let light: UInt32?
        let dark: UInt32?

        func color(for colorScheme: ColorScheme) -> Color {
            guard let rgb = colorScheme == .dark ? dark : light else { return .primary }
            return Color(red: Double((rgb >> 16) & 255) / 255,
                         green: Double((rgb >> 8) & 255) / 255,
                         blue: Double(rgb & 255) / 255)
        }
    }

    private struct Catalog: Decodable {
        struct Glyph: Decodable {
            let font: String
            let codePoint: UInt32
            let size: CGFloat
        }

        struct Rule: Decodable {
            let icon: String
            let pattern: String
            let caseInsensitive: Bool?
            let light: UInt32?
            let dark: UInt32?
        }

        let glyphs: [String: Glyph]
        let fileNames: [Rule]
        let filePaths: [Rule]
        let directoryNames: [Rule]
        let directoryPaths: [Rule]
    }

    private struct Rule {
        let definition: Catalog.Rule
        let pattern: NSRegularExpression
    }

    private let glyphs: [String: Catalog.Glyph]
    private let fileNames: [Rule]
    private let filePaths: [Rule]
    private let directoryNames: [Rule]
    private let directoryPaths: [Rule]
    private let fonts: [String: CGFont]
    private var images: [String: NSImage] = [:]

    static let shared = AtomFileIcons(bundle: .main)

    init?(bundle: Bundle) {
        guard let url = bundle.url(forResource: "AtomFileIcons", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return nil }

        glyphs = catalog.glyphs
        fileNames = Self.compile(catalog.fileNames)
        filePaths = Self.compile(catalog.filePaths)
        directoryNames = Self.compile(catalog.directoryNames)
        directoryPaths = Self.compile(catalog.directoryPaths)
        fonts = Set(glyphs.values.map(\.font)).reduce(into: [:]) { fonts, name in
            guard let url = bundle.url(forResource: "AtomFileIcons-\(name)", withExtension: "ttf"),
                  let provider = CGDataProvider(url: url as CFURL) else { return }
            fonts[name] = CGFont(provider)
        }
    }

    func icon(for entry: RemoteFile, linkTargetKind: RemoteFile.LinkTargetKind?) -> Icon? {
        let match: Catalog.Rule?
        let fallback: String
        switch entry.kind {
        case .file:
            match = Self.match(entry.path, in: filePaths) ?? Self.match(entry.name, in: fileNames)
            fallback = "default-icon"
        case .directory:
            match = Self.match(entry.path, in: directoryPaths) ?? Self.match(entry.name, in: directoryNames)
            fallback = "icon-file-directory"
        case .symbolicLink:
            match = nil
            switch linkTargetKind {
            case .directory: fallback = "icon-file-symlink-directory"
            case .file: fallback = "icon-file-symlink-file"
            case nil: fallback = "icon-link"
            }
        case .other:
            return nil
        }

        guard let image = image(for: match?.icon ?? fallback) else { return nil }
        return Icon(image: image, light: match?.light, dark: match?.dark)
    }

    private static func compile(_ rules: [Catalog.Rule]) -> [Rule] {
        rules.compactMap { rule in
            let options: NSRegularExpression.Options = rule.caseInsensitive == true ? .caseInsensitive : []
            guard let pattern = try? NSRegularExpression(pattern: rule.pattern, options: options) else { return nil }
            return Rule(definition: rule, pattern: pattern)
        }
    }

    private static func match(_ name: String, in rules: [Rule]) -> Catalog.Rule? {
        let range = NSRange(location: 0, length: name.utf16.count)
        return rules.first { $0.pattern.firstMatch(in: name, range: range) != nil }?.definition
    }

    private func image(for name: String) -> NSImage? {
        if let image = images[name] { return image }
        guard let glyph = glyphs[name], let graphicsFont = fonts[glyph.font],
              let scalar = Unicode.Scalar(glyph.codePoint) else { return nil }
        let font = CTFontCreateWithGraphicsFont(graphicsFont, glyph.size, nil, nil)
        let characters = Array(String(scalar).utf16)
        var indices = [CGGlyph](repeating: 0, count: characters.count)
        guard CTFontGetGlyphsForCharacters(font, characters, &indices, characters.count),
              let path = CTFontCreatePathForGlyph(font, indices[0], nil) else { return nil }

        let bounds = path.boundingBoxOfPath
        let side: CGFloat = 16
        let longestSide = max(bounds.width, bounds.height)
        guard longestSide > 0 else { return nil }
        let scale = min(1, side / longestSide)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: rect.midX - bounds.midX * scale, y: rect.midY - bounds.midY * scale)
            context.scaleBy(x: scale, y: scale)
            context.addPath(path)
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath()
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        images[name] = image
        return image
    }
}
