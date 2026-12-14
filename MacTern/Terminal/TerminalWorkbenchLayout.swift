import Foundation
import Observation

enum WorkbenchTerminalChoice: Hashable {
    case session(UUID)
    case newTerminal(HostProfile.ID)
}

@MainActor @Observable
final class TerminalWorkbenchModel {
    private(set) var layout: TerminalWorkbenchLayout?
    private(set) var selection: Set<UUID> = []
    var broadcastsInput = false
    var command = ""
    var showsComposer = true

    func add(_ id: UUID) {
        guard layout?.terminals.contains(id) != true else { return }
        if let layout {
            let (neighbor, depth) = layout.insertionPoint
            self.layout = layout.replacing(neighbor) { pane in
                .split(UUID(), depth.isMultiple(of: 2) ? .horizontal : .vertical, 0.5, pane, .terminal(id))
            }
        } else {
            layout = .terminal(id)
        }
        if !broadcastsInput { selection.insert(id) }
    }

    func remove(_ id: UUID) {
        layout = layout?.removing(id)
        selection.remove(id)
        if selection.isEmpty { broadcastsInput = false }
    }

    func reset() {
        layout = nil
        selection.removeAll()
        broadcastsInput = false
        command = ""
        showsComposer = true
    }

    func setSelected(_ id: UUID, _ selected: Bool) {
        if selected { selection.insert(id) } else { selection.remove(id) }
        if selection.isEmpty { broadcastsInput = false }
    }

    func selectAll(_ selected: Bool) {
        selection = selected ? Set(layout?.terminals ?? []) : []
        if selection.isEmpty { broadcastsInput = false }
    }

    func move(_ id: UUID, to neighbor: UUID, at position: TerminalWorkbenchLayout.Position) {
        guard let layout, id != neighbor,
              layout.terminals.contains(id), layout.terminals.contains(neighbor) else { return }

        if position == .center {
            self.layout = layout.swapping(id, neighbor)
        } else {
            self.layout = layout.removing(id)?.replacing(neighbor) { pane in
                let axis: TerminalWorkbenchLayout.Axis = position == .left || position == .right ? .horizontal : .vertical
                let before = position == .left || position == .top
                return .split(UUID(), axis, 0.5, before ? .terminal(id) : pane, before ? pane : .terminal(id))
            }
        }
    }

    func resize(_ id: UUID, to fraction: CGFloat) {
        layout = layout?.resizing(id, to: fraction)
    }
}

indirect enum TerminalWorkbenchLayout {
    enum Axis { case horizontal, vertical }

    enum Position {
        case left, right, top, bottom, center

        init(at point: CGPoint, in size: CGSize) {
            let x = point.x / max(1, size.width)
            let y = point.y / max(1, size.height)
            let distances: [(Self, CGFloat)] = [(.left, x), (.right, 1 - x), (.top, y), (.bottom, 1 - y)]
            let closest = distances.min { $0.1 < $1.1 }
            self = closest.flatMap { $0.1 < 0.25 ? $0.0 : nil } ?? .center
        }
    }

    struct Pane: Identifiable {
        let id: UUID
        let frame: CGRect
    }

    struct Divider: Identifiable {
        let id: UUID
        let axis: Axis
        let frame: CGRect
        let origin: CGFloat
        let length: CGFloat
        let fractions: ClosedRange<CGFloat>

        func fraction(at point: CGPoint) -> CGFloat {
            let location = axis == .horizontal ? point.x : point.y
            return min(max((location - origin - TerminalWorkbenchLayout.gap / 2) / length,
                           fractions.lowerBound), fractions.upperBound)
        }
    }

    struct Arrangement {
        var panes: [Pane] = []
        var dividers: [Divider] = []
    }

    case terminal(UUID)
    case split(UUID, Axis, CGFloat, Self, Self)

    private static let gap: CGFloat = 8

    var terminals: [UUID] {
        switch self {
        case .terminal(let id): [id]
        case let .split(_, _, _, first, second): first.terminals + second.terminals
        }
    }

    var insertionPoint: (UUID, Int) {
        switch self {
        case .terminal(let id):
            return (id, 0)
        case let .split(_, _, _, first, second):
            let a = first.insertionPoint
            let b = second.insertionPoint
            let (id, depth) = a.1 <= b.1 ? a : b
            return (id, depth + 1)
        }
    }

    func replacing(_ id: UUID, with replacement: (Self) -> Self) -> Self {
        switch self {
        case .terminal(let value): value == id ? replacement(self) : self
        case let .split(split, axis, fraction, first, second):
            .split(split, axis, fraction, first.replacing(id, with: replacement), second.replacing(id, with: replacement))
        }
    }

    func swapping(_ a: UUID, _ b: UUID) -> Self {
        switch self {
        case .terminal(let id): .terminal(id == a ? b : id == b ? a : id)
        case let .split(split, axis, fraction, first, second):
            .split(split, axis, fraction, first.swapping(a, b), second.swapping(a, b))
        }
    }

    func removing(_ id: UUID) -> Self? {
        switch self {
        case .terminal(let value):
            return value == id ? nil : self
        case let .split(split, axis, fraction, first, second):
            let leading = first.removing(id)
            let trailing = second.removing(id)
            guard let leading, let trailing else { return leading ?? trailing }
            return .split(split, axis, fraction, leading, trailing)
        }
    }

    func resizing(_ id: UUID, to fraction: CGFloat) -> Self {
        switch self {
        case .terminal: self
        case let .split(split, axis, oldFraction, first, second):
            if split == id {
                .split(split, axis, fraction, first, second)
            } else {
                .split(split, axis, oldFraction, first.resizing(id, to: fraction), second.resizing(id, to: fraction))
            }
        }
    }

    var minimumSize: CGSize {
        switch self {
        case .terminal:
            return CGSize(width: 212, height: 123)
        case let .split(_, axis, _, first, second):
            let a = first.minimumSize
            let b = second.minimumSize
            switch axis {
            case .horizontal: return CGSize(width: a.width + Self.gap + b.width, height: max(a.height, b.height))
            case .vertical: return CGSize(width: max(a.width, b.width), height: a.height + Self.gap + b.height)
            }
        }
    }

    func arrangement(in size: CGSize) -> Arrangement {
        var result = Arrangement()
        arrange(in: CGRect(origin: .zero, size: size), into: &result)
        return result
    }

    private func arrange(in frame: CGRect, into result: inout Arrangement) {
        switch self {
        case .terminal(let id):
            result.panes.append(Pane(id: id, frame: frame))
        case let .split(id, axis, fraction, first, second):
            let horizontal = axis == .horizontal
            let length = (horizontal ? frame.width : frame.height) - Self.gap
            let firstMin = horizontal ? first.minimumSize.width : first.minimumSize.height
            let secondMin = horizontal ? second.minimumSize.width : second.minimumSize.height
            let lower = firstMin / length
            let upper = max(lower, 1 - secondMin / length)
            let firstLength = min(max(fraction, lower), upper) * length
            var leading = frame
            var trailing = frame
            var divider = frame
            if horizontal {
                leading.size.width = firstLength
                divider.origin.x += firstLength
                divider.size.width = Self.gap
                trailing.origin.x += firstLength + Self.gap
                trailing.size.width = length - firstLength
            } else {
                leading.size.height = firstLength
                divider.origin.y += firstLength
                divider.size.height = Self.gap
                trailing.origin.y += firstLength + Self.gap
                trailing.size.height = length - firstLength
            }
            result.dividers.append(Divider(id: id, axis: axis, frame: divider,
                                           origin: horizontal ? frame.minX : frame.minY,
                                           length: length, fractions: lower...upper))
            first.arrange(in: leading, into: &result)
            second.arrange(in: trailing, into: &result)
        }
    }
}
