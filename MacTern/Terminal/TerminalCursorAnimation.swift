import CoreGraphics
import Foundation

struct TerminalCursorAnimation {
    enum Style: Equatable {
        case block, bar, underline
    }

    private struct Move {
        let start: TimeInterval
        let duration: TimeInterval
        let offset: CGPoint
        let stretches: Bool
        let horizontal: Bool

        func sample(at time: TimeInterval) -> (offset: CGPoint, scale: CGFloat) {
            let progress = min(1, max(0, (time - start) / duration))
            let amount = stretches ? CursorBlinkTiming.Easing.easeOut.value(at: progress) : 1 - pow(1 - progress, 2)
            let scale = stretches ? 1 + 0.65 * (1 - abs(2 * progress - 1)) : 1
            return (CGPoint(x: offset.x * (1 - amount), y: offset.y * (1 - amount)), scale)
        }
    }

    private var target: CGRect?
    private var style: Style?
    private var move: Move?
    private var blinkStart: TimeInterval = 0

    mutating func restartBlink(at time: TimeInterval) {
        blinkStart = time
    }

    mutating func resetMovement() {
        target = nil
        style = nil
        move = nil
    }

    mutating func update(target: CGRect?, style: Style, cell: CGSize, effects: TerminalCursorEffects,
                         interactive: Bool, canAnimate: Bool, at time: TimeInterval) {
        if let move, time >= move.start + move.duration { self.move = nil }
        let previous = self.target
        let sameStyle = self.style == style
        self.target = target
        self.style = style
        guard canAnimate, sameStyle, let previous, let target, cell.width > 0, cell.height > 0 else {
            move = nil
            return
        }
        guard target != previous else { return }

        let columns = abs(target.minX - previous.minX) / cell.width
        let rows = abs(target.minY - previous.minY) / cell.height
        let stretches = style == .block && effects.animatesLargeMoves && (columns >= 3 || rows >= 2)
            && (!effects.largeMovesOnlyInInteractiveApps || interactive)
        let slides = style != .block && effects.smoothTyping && rows == 0 && columns > 0 && columns <= 2.01
        guard stretches || slides else { move = nil; return }

        let currentOffset = move?.sample(at: time).offset ?? .zero
        move = Move(start: time, duration: slides ? 0.05 : 0.16,
                    offset: CGPoint(x: (slides ? previous.minX - target.minX : previous.midX - target.midX) + currentOffset.x,
                                    y: previous.midY - target.midY + currentOffset.y),
                    stretches: stretches, horizontal: columns >= rows)
    }

    var isMoving: Bool { move != nil }

    func frame(at time: TimeInterval) -> CGRect? {
        guard let target, let move else { return target }
        let pose = move.sample(at: time)
        let width = move.horizontal ? target.width * pose.scale : target.width
        let height = move.horizontal ? target.height : target.height * pose.scale
        return CGRect(x: target.midX - width / 2 + pose.offset.x, y: target.midY - height / 2 + pose.offset.y,
                      width: width, height: height)
    }

    func opacity(blinks: Bool, focused: Bool, canAnimate: Bool, effects: TerminalCursorEffects,
                 at time: TimeInterval) -> CGFloat {
        guard focused else { return effects.hidesWhenUnfocused ? 0 : 1 }
        guard blinks, canAnimate else { return 1 }
        let elapsed = max(0, time - blinkStart)
        guard effects.smoothBlink else { return elapsed.truncatingRemainder(dividingBy: 1.4) < 0.7 ? 1 : 0 }
        let timing = effects.blinkTiming
        let visible = timing.seconds(timing.visible)
        let hidden = timing.seconds(timing.hidden)
        let fadeOut = timing.seconds(timing.fadeOut)
        let fadeIn = timing.seconds(timing.fadeIn)
        let phase = elapsed.truncatingRemainder(dividingBy: visible + fadeOut + hidden + fadeIn)
        if phase < visible { return 1 }
        if phase < visible + fadeOut { return 1 - timing.easing.value(at: (phase - visible) / fadeOut) }
        if phase < visible + fadeOut + hidden { return 0 }
        return timing.easing.value(at: (phase - visible - fadeOut - hidden) / fadeIn)
    }
}
