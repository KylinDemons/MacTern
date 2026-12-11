import CoreGraphics
import Foundation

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
}

struct TerminalCursorPreferences: Codable, Equatable {
    var shape = TerminalCursorShape.block
    var blinks = true
    var effects = TerminalCursorEffects()
}

struct CursorBlinkTiming: Codable, Equatable {
    enum Easing: String, Codable, CaseIterable {
        case linear, easeIn, easeOut, easeInOut

        func value(at fraction: Double) -> CGFloat {
            let x = min(1, max(0, fraction))
            guard self != .linear, x > 0, x < 1 else { return x }
            let points: (Double, Double) = switch self {
            case .linear: (0, 1)
            case .easeIn: (0.42, 1)
            case .easeOut: (0, 0.58)
            case .easeInOut: (0.42, 0.58)
            }
            func coordinate(_ t: Double, _ a: Double, _ b: Double) -> Double {
                let u = 1 - t
                return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
            }
            var lower = 0.0
            var upper = 1.0
            for _ in 0..<14 {
                let t = (lower + upper) / 2
                if coordinate(t, points.0, points.1) < x { lower = t } else { upper = t }
            }
            return coordinate((lower + upper) / 2, 0, 1)
        }
    }

    static let durationRange = 50...2_000
    var fadeIn = 250
    var fadeOut = 250
    var visible = 450
    var hidden = 450
    var easing = Easing.easeInOut

    func seconds(_ milliseconds: Int) -> TimeInterval {
        Double(min(max(milliseconds, Self.durationRange.lowerBound), Self.durationRange.upperBound)) / 1_000
    }
}

struct TerminalCursorEffects: Codable, Equatable {
    var castsShadow = false
    var smoothBlink = true
    var blinkTiming = CursorBlinkTiming()
    var animatesLargeMoves = false
    var largeMovesOnlyInInteractiveApps = true
    var smoothTyping = false
    var hidesWhenUnfocused = false
}
