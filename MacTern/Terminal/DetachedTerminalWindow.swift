import AppKit
import SwiftUI

@MainActor
final class DetachedTerminalWindow: NSObject, NSWindowDelegate {
    enum Origin {
        case host, workbench

        var returnLabel: LocalizedStringResource {
            switch self {
            case .host: "Move Back to Host View"
            case .workbench: "Move Back to Workbench"
            }
        }
    }

    let origin: Origin
    let workbenchTarget: Bool?
    private let session: TerminalSession
    private weak var workspace: WorkspaceModel?
    private let window: NSWindow
    private let showMainWindow: () -> Void
    private var returnsSession = true

    init(session: TerminalSession, workspace: WorkspaceModel, origin: Origin, workbenchTarget: Bool?,
         showMainWindow: @escaping () -> Void) {
        self.session = session
        self.workspace = workspace
        self.origin = origin
        self.workbenchTarget = workbenchTarget
        self.showMainWindow = showMainWindow
        let frame = NSRect(x: 0, y: 0, width: 780, height: 510)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = session.title
        window.identifier = NSUserInterfaceItemIdentifier("detached-terminal")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 380, height: 250)
        window.tabbingMode = .disallowed
        window.delegate = self
        if let screen = NSApp.keyWindow?.screen {
            let available = screen.visibleFrame
            let offset = CGFloat(workspace.detachedSessions(for: session.host).count % 5) * 24
            window.setFrameTopLeftPoint(NSPoint(x: max(available.minX, available.midX - frame.width / 2 + offset),
                                                y: min(available.maxY, available.midY + frame.height / 2 - offset)))
        } else {
            window.center()
        }
    }

    func show() {
        guard let workspace else { return }
        if !(window.contentView is NSHostingView<DetachedTerminalView>) {
            let root = DetachedTerminalView(session: session, workspace: workspace, origin: origin,
                                            moveBack: { [weak self] in self?.window.performClose(nil) },
                                            close: { [weak self] in self?.confirmClose() },
                                            reconnect: { [weak self] in self?.reconnect() },
                                            showMainWindow: showMainWindow,
                                            setTitle: { [weak self] title in self?.window.title = title })
            window.contentView = NSHostingView(rootView: root)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self, window.isKeyWindow, let view = session.view, view.window === window else { return }
            window.makeFirstResponder(view)
        }
    }

    func dismiss() {
        returnsSession = false
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.attachedSheet == nil
    }

    func windowWillClose(_ notification: Notification) {
        window.contentView = nil
        guard returnsSession else { return }
        workspace?.reattach(session, from: self)
        let showMainWindow = showMainWindow
        DispatchQueue.main.async { showMainWindow() }
    }

    private func reconnect() {
        workspace?.reconnectTerminal(session, showAuthorization: showMainWindow)
    }

    private func confirmClose() {
        guard let workspace, window.attachedSheet == nil else { return }
        guard session.state.isOpen else {
            workspace.close(session)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Terminal processes are still running. Are you sure you want to close?")
        alert.informativeText = String(localized: "Closing will interrupt the processes running in the terminal.")
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        let close = alert.addButton(withTitle: String(localized: "Close Terminal"))
        close.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            self.workspace?.close(session)
        }
    }
}

private struct DetachedTerminalView: View {
    let session: TerminalSession
    let workspace: WorkspaceModel
    let origin: DetachedTerminalWindow.Origin
    let moveBack: () -> Void
    let close: () -> Void
    let reconnect: () -> Void
    let showMainWindow: () -> Void
    let setTitle: (String) -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if session.title != session.host.name {
                    Label(session.host.name, systemImage: session.host.kind.icon)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(action: moveBack) {
                    Label {
                        Text(origin.returnLabel)
                    } icon: {
                        Image(systemName: "arrow.down.left.square")
                    }
                }
                .workspaceButtonStyle()
                Menu("Terminal Actions", systemImage: "ellipsis.circle") {
                    Button("Show Main Window", action: showMainWindow)
                    Button("Close Terminal", role: .destructive, action: close)
                }
                .labelStyle(.iconOnly)
                .fixedSize()
            }
            .controlSize(.small)
            TerminalPane(session: session, theme: workspace.terminalTheme, focusesOnMount: true, reconnect: reconnect)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .appAccentColor(workspace.appAccentColor)
        .modifier(TerminalPreferencesObserver(workspace: workspace))
        .onChange(of: session.title) { _, title in setTitle(title) }
    }
}
