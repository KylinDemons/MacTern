import AppKit

final class GhosttyFindBar: NSVisualEffectView, NSSearchFieldDelegate {
    let field = NSSearchField()
    var queryChanged: (() -> Void)?
    var advance: ((Bool) -> Void)?
    var close: (() -> Void)?

    private let caseButton = NSButton(checkboxWithTitle: "Aa", target: nil, action: nil)
    private let regexButton = NSButton(checkboxWithTitle: ".*", target: nil, action: nil)
    private let wordButton = NSButton(checkboxWithTitle: String(localized: "Word"), target: nil, action: nil)

    var options: TerminalFindOptions {
        TerminalFindOptions(caseSensitive: caseButton.state == .on,
                            regex: regexButton.state == .on,
                            wholeWord: wordButton.state == .on)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        field.placeholderString = String(localized: "Find")
        field.delegate = self
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configure(caseButton, title: String(localized: "Case Sensitive"))
        configure(regexButton, title: String(localized: "Regex"))
        configure(wordButton, title: String(localized: "Whole Word"))

        let previous = button("chevron.up", String(localized: "Previous"), #selector(previousMatch))
        let next = button("chevron.down", String(localized: "Next"), #selector(nextMatch))
        let close = button("xmark", String(localized: "Close"), #selector(closeBar))
        let stack = NSStackView(views: [field, previous, next, caseButton, regexButton, wordButton, close])
        stack.spacing = 4
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    private func configure(_ button: NSButton, title: String) {
        button.controlSize = .small
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.target = self
        button.action = #selector(changed)
    }

    private func button(_ symbol: String, _ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: title) ?? NSImage(),
                              target: self, action: action)
        button.bezelStyle = .texturedRounded
        button.controlSize = .small
        button.toolTip = title
        return button
    }

    func controlTextDidChange(_ notification: Notification) { queryChanged?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): close?()
        case #selector(NSResponder.insertNewline(_:)): advance?(!NSEvent.modifierFlags.contains(.shift))
        default: return false
        }
        return true
    }

    @objc private func changed() { queryChanged?() }
    @objc private func nextMatch() { advance?(true) }
    @objc private func previousMatch() { advance?(false) }
    @objc private func closeBar() { close?() }
}
