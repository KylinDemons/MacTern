import AppKit
import SwiftTerm

extension TerminalView {
    func terminalContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        func add(_ title: String, action: Selector, enabled: Bool = true, tag: Int = 0) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            item.tag = tag
        }

        add(String(localized: "Copy"), action: #selector(copy(_:)), enabled: selectionActive)
        add(String(localized: "Paste"), action: #selector(paste(_:)),
            enabled: NSPasteboard.general.availableType(from: [.string]) != nil)
        add(String(localized: "Select All"), action: #selector(selectAll(_:)))
        menu.addItem(.separator())
        add(String(localized: "Find…"), action: #selector(performFindPanelAction(_:)),
            tag: Int(NSFindPanelAction.showFindPanel.rawValue))
        add(String(localized: "Clear Terminal"), action: #selector(clearTerminalFromContextMenu(_:)))
        return menu
    }

    @objc private func clearTerminalFromContextMenu(_ sender: NSMenuItem) {
        guard let terminal = self as? LocalProcessTerminalView,
              terminal.process.running, !getTerminal().isCurrentBufferAlternate else {
            clearTerminal()
            return
        }

        selectNone()
        clearScrollback()
        // Let the shell redraw its entire prompt and any input already being edited.
        send(txt: "\u{0c}")
    }
}
