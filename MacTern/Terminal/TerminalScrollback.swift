import Dispatch
import Foundation
import SwiftTerm

struct TerminalScrollbackPreferences: Equatable {
    static let defaultLines = TerminalOptions.default.scrollback
    static let defaultUsesAvailableMemory = true
    static let maximumManualLines = 1_000_000

    var lines: Int {
        didSet { lines = Self.clamped(lines) }
    }
    var usesAvailableMemory: Bool

    init(lines: Int = Self.defaultLines, usesAvailableMemory: Bool = Self.defaultUsesAvailableMemory) {
        self.lines = Self.clamped(lines)
        self.usesAvailableMemory = usesAvailableMemory
    }

    private static func clamped(_ lines: Int) -> Int {
        min(max(0, lines), maximumManualLines)
    }
}

enum TerminalScrollbackBudget {
    static func bytesPerLine(columns: Int) -> UInt64 {
        // Cell storage, the line object, and its slot and allocator overhead.
        UInt64(max(80, columns)) * UInt64(MemoryLayout<CharData>.stride) + 192
    }

    static func bytes(physical: UInt64, available: UInt64?, retainedHistory: UInt64,
                      pressure: DispatchSource.MemoryPressureEvent) -> UInt64 {
        if pressure.contains(.critical) { return 0 }
        // Existing history is already included in the system's memory use. Count it back
        // when sizing the total budget so filling the buffer doesn't itself trigger a trim.
        let headroom = min(physical, (available ?? physical / 8) + retainedHistory)
        let normalBudget = min(physical / 5, headroom / 3)
        return pressure.contains(.warning) ? min(normalBudget / 4, physical / 64) : normalBudget
    }
}

@MainActor
final class TerminalScrollbackMemoryMonitor {
    private let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                          queue: .main)
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private(set) var pressure = DispatchSource.MemoryPressureEvent(
        rawValue: UInt(clamping: MacMetricsCollector.memoryPressureLevel() ?? 0)
    )

    init(refresh: @escaping @MainActor (Bool) -> Void) {
        pressureSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pressure = self.pressureSource.data
                refresh(true)
            }
        }
        timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .seconds(1))
        timer.setEventHandler {
            MainActor.assumeIsolated { refresh(false) }
        }
        pressureSource.activate()
        timer.activate()
    }

    deinit {
        pressureSource.cancel()
        timer.cancel()
    }
}
