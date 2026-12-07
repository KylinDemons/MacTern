import AppKit
import SwiftTerm

final class ConsoleTerminalView: TerminalView, TerminalRenderingView {
    let rendering = TerminalRendering()
    var renderingMode = RenderingMode.software {
        didSet { if renderingMode != oldValue { updateRenderer() } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRenderer()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        terminalContextMenu()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        localizeFindBar(in: subview)
    }
}

final class ProcessTerminalView: LocalProcessTerminalView, TerminalRenderingView {
    var outputDecoder: TerminalTranscoder?
    let rendering = TerminalRendering()
    var renderingMode = RenderingMode.software {
        didSet { if renderingMode != oldValue { updateRenderer() } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRenderer()
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let decoded = outputDecoder?.convert(slice) ?? slice
        if !decoded.isEmpty { super.dataReceived(slice: decoded) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        terminalContextMenu()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        localizeFindBar(in: subview)
    }
}

// SwiftTerm builds its find bar lazily with English labels and does not expose a localization API.
// Only update the text on the find controls. SwiftTerm continues to own their actions and state.
private func localizeFindBar(in subview: NSView) {
    guard subview is NSVisualEffectView,
          let stack = subview.subviews.compactMap({ $0 as? NSStackView }).first,
          let field = stack.arrangedSubviews.first as? NSSearchField,
          field.placeholderString == "Find" else { return }

    field.placeholderString = String(localized: "Find")
    for button in stack.arrangedSubviews.compactMap({ $0 as? NSButton }) {
        let tooltip: String
        switch button.toolTip {
        case "Previous": tooltip = String(localized: "Previous")
        case "Next": tooltip = String(localized: "Next")
        case "Close": tooltip = String(localized: "Close")
        case "Case Sensitive": tooltip = String(localized: "Case Sensitive")
        case "Regex": tooltip = String(localized: "Regex")
        case "Whole Word":
            tooltip = String(localized: "Whole Word")
            button.title = String(localized: "Word")
        default:
            continue
        }
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
    }
}
