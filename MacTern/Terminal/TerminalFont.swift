import AppKit
import SwiftTerm

struct TerminalFontPreferences: Codable, Equatable {
    static let sizeRange = 8...72

    private(set) var family: String?
    private(set) var face = SystemTerminalWeight.regular.rawValue
    private var pointSize = 13
    var usesLigatures = false
    var antialiasesText = true

    var size: Int {
        get { Self.clampedSize(pointSize) }
        set { pointSize = Self.clampedSize(newValue) }
    }

    mutating func select(_ family: TerminalFontFamily) {
        select(family.defaultFace, in: family)
    }

    mutating func select(_ face: TerminalFontFace, in family: TerminalFontFamily) {
        self.family = family.id
        self.face = face.id
    }

    @MainActor func apply(to view: TerminalView) {
        let font = nativeFont
        if view.font != font { view.font = font }
        view.useLigatures = usesLigatures
        view.antialiasText = antialiasesText
    }

    @MainActor var nativeFont: NSFont {
        let pointSize = CGFloat(size)
        if let family {
            if let font = NSFont(name: face, size: pointSize), font.familyName == family, font.isFixedPitch {
                return font
            }
            if let fallback = TerminalFontFamily.installedFamily(named: family),
               let font = NSFont(name: fallback.defaultFace.id, size: pointSize) {
                return font
            }
        }
        let weight = family == nil ? SystemTerminalWeight(rawValue: face) ?? .regular : .regular
        return .monospacedSystemFont(ofSize: pointSize, weight: weight.nativeWeight)
    }

    private static func clampedSize(_ size: Int) -> Int {
        min(max(size, sizeRange.lowerBound), sizeRange.upperBound)
    }
}

struct TerminalFontFace: Identifiable {
    let id: String
    let title: String
}

struct TerminalFontFamily: Identifiable {
    let id: String?
    let title: String
    let faces: [TerminalFontFace]
    let defaultFace: TerminalFontFace

    static let system = Self(
        id: nil, title: String(localized: "System Monospaced"),
        faces: SystemTerminalWeight.allCases.map(\.face), defaultFace: SystemTerminalWeight.regular.face
    )

    @MainActor static func installedFamilies() -> [Self] {
        let manager = NSFontManager.shared
        let fixedPitchNames = Set(manager.availableFontNames(with: .fixedPitchFontMask) ?? [])
        return manager.availableFontFamilies.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .compactMap { installedFamily(named: $0, manager: manager, fixedPitchNames: fixedPitchNames) }
    }

    @MainActor static func installedFamily(named name: String) -> Self? {
        let manager = NSFontManager.shared
        let fixedPitchNames = Set(manager.availableFontNames(with: .fixedPitchFontMask) ?? [])
        return installedFamily(named: name, manager: manager, fixedPitchNames: fixedPitchNames)
    }

    @MainActor private static func installedFamily(named name: String, manager: NSFontManager, fixedPitchNames: Set<String>) -> Self? {
        let members = manager.availableMembers(ofFontFamily: name) ?? []
        let faces: [TerminalFontFace] = members.compactMap { member in
            guard member.count >= 2, let postScriptName = member[0] as? String,
                  fixedPitchNames.contains(postScriptName), let title = member[1] as? String else { return nil }
            return TerminalFontFace(id: postScriptName, title: title)
        }
        guard let defaultFace = faces.first(where: { $0.title.caseInsensitiveCompare("Regular") == .orderedSame })
            ?? faces.first else { return nil }
        return Self(id: name, title: name, faces: faces, defaultFace: defaultFace)
    }
}

private enum SystemTerminalWeight: String, CaseIterable {
    case ultraLight, thin, light, regular, medium, semibold, bold, heavy, black

    var nativeWeight: NSFont.Weight {
        switch self {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        }
    }

    var face: TerminalFontFace {
        let title: String = switch self {
        case .ultraLight: String(localized: "Ultra Light")
        case .thin: String(localized: "Thin")
        case .light: String(localized: "Light Weight")
        case .regular: String(localized: "Regular")
        case .medium: String(localized: "Medium")
        case .semibold: String(localized: "Semibold")
        case .bold: String(localized: "Bold")
        case .heavy: String(localized: "Heavy")
        case .black: String(localized: "Black Weight")
        }
        return TerminalFontFace(id: rawValue, title: title)
    }
}
