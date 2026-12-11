import AppKit
import GhosttyVt

final class GhosttyTerminalProgress: NSView {
    private let fill = CALayer()
    private var progress: CGFloat?
    private var expires: Task<Void, Never>?
    private static let slide = "progressSlide"

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(fill)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }
    deinit { expires?.cancel() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateFrame()
    }

    func show(_ report: GhosttyTerminalProgressReport) {
        expires?.cancel()
        if report.state == GHOSTTY_TERMINAL_PROGRESS_STATE_REMOVE {
            clear()
            return
        }

        let color: NSColor = switch report.state {
        case GHOSTTY_TERMINAL_PROGRESS_STATE_ERROR: .systemRed
        case GHOSTTY_TERMINAL_PROGRESS_STATE_PAUSE: .systemOrange
        default: .controlAccentColor
        }
        if report.state == GHOSTTY_TERMINAL_PROGRESS_STATE_INDETERMINATE {
            progress = nil
        } else if report.progress >= 0 {
            progress = min(1, CGFloat(report.progress) / 100)
        } else if progress == nil {
            progress = report.state == GHOSTTY_TERMINAL_PROGRESS_STATE_SET ? 0 : 1
        }
        layer?.backgroundColor = progress == nil ? color.withAlphaComponent(0.3).cgColor : nil
        fill.backgroundColor = color.cgColor
        isHidden = false
        updateFrame()

        expires = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    private func clear() {
        expires?.cancel()
        expires = nil
        progress = nil
        isHidden = true
        fill.removeAnimation(forKey: Self.slide)
    }

    private func updateFrame() {
        guard !isHidden else { return }
        fill.removeAnimation(forKey: Self.slide)
        let width = bounds.width * (progress ?? 0.25)
        let animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(!animates || progress == nil)
        CATransaction.setAnimationDuration(0.2)
        fill.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        CATransaction.commit()
        if animates, progress == nil, width > 0 {
            let motion = CABasicAnimation(keyPath: "position.x")
            motion.fromValue = width / 2
            motion.toValue = bounds.width - width / 2
            motion.duration = 1.2
            motion.autoreverses = true
            motion.repeatCount = .infinity
            motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fill.add(motion, forKey: Self.slide)
        }
    }
}
