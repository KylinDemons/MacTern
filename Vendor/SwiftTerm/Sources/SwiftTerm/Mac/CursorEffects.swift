#if os(macOS)
import AppKit
import QuartzCore

/// Timing for a full smooth blink cycle. Durations are in milliseconds.
public struct CursorBlinkTiming: Codable, Equatable {
    public enum Easing: String, Codable, CaseIterable {
        case linear, easeIn, easeOut, easeInOut

        var function: CAMediaTimingFunction {
            let name: CAMediaTimingFunctionName = switch self {
            case .linear: .linear
            case .easeIn: .easeIn
            case .easeOut: .easeOut
            case .easeInOut: .easeInEaseOut
            }
            return CAMediaTimingFunction(name: name)
        }
    }

    public static let durationRange = 50...2000

    public var fadeIn = 250
    public var fadeOut = 250
    public var visible = 450
    public var hidden = 450
    public var easing = Easing.easeInOut

    public init() {}

    func apply(to animation: CAKeyframeAnimation) {
        let durations = [visible, fadeOut, hidden, fadeIn].map {
            Double(min(max($0, Self.durationRange.lowerBound), Self.durationRange.upperBound))
        }
        let total = durations.reduce(0, +)
        var elapsed = 0.0
        animation.duration = total / 1000
        animation.values = [1, 1, 0, 0, 1]
        animation.keyTimes = [0] + durations.map {
            elapsed += $0
            return NSNumber(value: elapsed / total)
        }
        let linear = Easing.linear.function
        animation.timingFunctions = [linear, easing.function, linear, easing.function]
    }
}

/// Optional presentation effects for the macOS Core Graphics cursor.
public struct CursorEffects: Codable, Equatable {
    public var castsShadow = false
    public var smoothBlink = true
    public var blinkTiming = CursorBlinkTiming()
    public var animatesLargeMoves = false
    public var largeMovesOnlyInInteractiveApps = true
    public var smoothTyping = false
    public var hidesWhenUnfocused = false

    public init() {}
}

extension CursorStyle {
    var isBlock: Bool { self == .steadyBlock || self == .blinkBlock }

    var blinks: Bool { self == .blinkBlock || self == .blinkBar || self == .blinkUnderline }
}
#endif
