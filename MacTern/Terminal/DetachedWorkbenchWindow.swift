import AppKit
import SwiftUI

@MainActor
final class DetachedWorkbenchWindow: NSObject, NSWindowDelegate {
    let model: TerminalWorkbenchModel
    let showMainWindow: () -> Void
    private weak var workspace: WorkspaceModel?
    private let window: NSWindow

    var isKey: Bool { window.isKeyWindow }

    init(model: TerminalWorkbenchModel, workspace: WorkspaceModel, showMainWindow: @escaping () -> Void) {
        self.model = model
        self.workspace = workspace
        self.showMainWindow = showMainWindow

        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        let available = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 980, height: 680)
        let size = NSSize(width: min(980, available.width), height: min(680, available.height - 32))
        window = NSWindow(contentRect: NSRect(origin: available.origin, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = String(localized: "Terminal Workbench")
        window.identifier = NSUserInterfaceItemIdentifier("detached-workbench")
        window.contentMinSize = NSSize(width: 480, height: 320)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()

        let root = TerminalWorkbench(workspace: workspace, model: model,
                                     close: { [weak self] in self?.requestClose($0) },
                                     detach: { [weak self] in self?.detach($0) },
                                     showMainWindow: showMainWindow)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            .appAccentColor(workspace.appAccentColor)
            .modifier(TerminalPreferencesObserver(workspace: workspace))
        window.contentView = NSHostingView(rootView: root)
    }

    func show() {
        guard window.contentView != nil else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.attachedSheet == nil else { return false }
        guard let workspace, let layout = model.layout else { return true }
        let placed = Set(layout.terminals)
        guard workspace.sessions.contains(where: { placed.contains($0.id) && $0.state.isOpen }) else { return true }
        confirmClose(title: String(localized: "Close Workbench")) { [weak self] in self?.dismiss() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        window.contentView = nil
        workspace?.closeWorkbench(self)
    }

    private func detach(_ session: TerminalSession) {
        workspace?.detach(session, from: .workbench(model), showMainWindow: showMainWindow)
    }

    private func requestClose(_ session: TerminalSession) {
        guard let workspace else { return }
        if session.state.isOpen {
            confirmClose(title: String(localized: "Close Terminal")) { [weak workspace, weak session] in
                guard let session else { return }
                workspace?.close(session)
            }
        } else {
            workspace.close(session)
        }
    }

    private func confirmClose(title: String, action: @escaping () -> Void) {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Terminal processes are still running. Are you sure you want to close?")
        alert.informativeText = String(localized: "Closing will interrupt the processes running in the terminal.")
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: title).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { action() }
        }
    }
}
