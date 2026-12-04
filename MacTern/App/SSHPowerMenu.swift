import AppKit
import SwiftUI

struct SSHPowerMenuAnchor: NSViewRepresentable {
    let menu: SSHPowerMenu

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        menu.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

@MainActor
final class SSHPowerMenu: NSObject {
    weak var anchor: NSView?
    private var selection: SSHPowerAction?

    func open() -> SSHPowerAction? {
        guard let anchor, anchor.window != nil else { return nil }
        selection = nil

        let menu = NSMenu()
        for action in SSHPowerAction.allCases {
            let item = NSMenuItem(title: String(localized: action.title),
                                  action: #selector(selectAction(_:)), keyEquivalent: "")
            item.representedObject = action.rawValue
            item.target = self
            menu.addItem(item)
        }
        let location = NSPoint(x: anchor.bounds.minX, y: anchor.bounds.minY - 4)
        guard menu.popUp(positioning: nil, at: location, in: anchor) else { return nil }
        return selection
    }

    @objc private func selectAction(_ item: NSMenuItem) {
        selection = (item.representedObject as? String).flatMap(SSHPowerAction.init(rawValue:))
    }
}
