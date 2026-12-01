import Foundation
import SwiftTerm

enum TerminalCursorShape: String, CaseIterable, Codable, Identifiable {
    case underline, bar, block

    var id: Self { self }

    var title: String {
        switch self {
        case .underline: String(localized: "Underline")
        case .bar: String(localized: "Vertical Bar")
        case .block: String(localized: "Block Cursor")
        }
    }

    func style(blinks: Bool) -> CursorStyle {
        switch self {
        case .underline: blinks ? .blinkUnderline : .steadyUnderline
        case .bar: blinks ? .blinkBar : .steadyBar
        case .block: blinks ? .blinkBlock : .steadyBlock
        }
    }
}

struct TerminalCursorPreferences: Codable, Equatable {
    var shape = TerminalCursorShape.block
    var blinks = true
    var effects = CursorEffects()

    @MainActor func apply(to view: TerminalView) {
        view.configureCursor(defaultStyle: shape.style(blinks: blinks), effects: effects)
    }
}
