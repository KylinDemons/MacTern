import SwiftUI

struct TerminalWorkspace: View {
    @Environment(\.appAccentColor) private var accentColor
    let workspace: WorkspaceModel
    let host: HostProfile
    let close: (TerminalSession) -> Void
    let detach: (TerminalSession) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let first = workspace.primary(for: host) {
                toolbar(first)
                if let second = workspace.secondary(for: host) {
                    HSplitView {
                        pane(first)
                            .frame(minWidth: 194, maxWidth: .infinity)
                        pane(second)
                            .frame(minWidth: 194, maxWidth: .infinity)
                    }
                } else {
                    pane(first)
                }
            } else {
                ContentUnavailableView {
                    Label(host.kind == .serial ? String(localized: "Serial Console") : String(localized: "Terminal"),
                          systemImage: host.kind.icon)
                } description: {
                    if host.kind == .serial {
                        Text("Open the saved serial device to start a console session.")
                    } else if host.kind == .ssh {
                        Text("Run commands on the host")
                    } else {
                        Text("Open a terminal session for \(host.name).")
                    }
                } actions: {
                    HStack(spacing: 8) {
                        Button(host.kind == .local ? String(localized: "Open Terminal") : String(localized: "Connect")) {
                            workspace.openTerminal(for: host)
                        }
                        .workspaceButtonStyle(prominent: true)
                        let detached = workspace.detachedSessions(for: host)
                        if !detached.isEmpty {
                            Menu("Show Detached Terminals") {
                                ForEach(detached) { session in
                                    Button(session.title) { workspace.focusDetachedTerminal(session) }
                                }
                            }
                            .fixedSize()
                        }
                    }
                }
            }
        }
        .padding([.horizontal, .bottom], 14)
    }

    private func pane(_ session: TerminalSession) -> some View {
        TerminalPane(session: session, theme: workspace.terminalTheme) {
            workspace.reconnect(session, to: host)
        }
    }

    private func toolbar(_ primary: TerminalSession) -> some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                WorkspaceControlGroup {
                    HStack(spacing: 6) {
                        ForEach(workspace.attachedSessions.filter { $0.host.id == host.id }) { session in
                            tab(session, active: workspace.primary(for: host)?.id == session.id
                                || workspace.secondary(for: host)?.id == session.id)
                        }
                    }
                }
                .padding(5)
            }
            .scrollIndicators(.hidden)
            Spacer(minLength: 0)
            WorkspaceControlGroup {
                HStack(spacing: 8) {
                    Button {
                        workspace.openTerminal(for: host)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .workspaceButtonStyle()
                    .help("New Terminal (⌘T)")
                    .accessibilityLabel("New Terminal")
                    if host.kind != .serial {
                        Button {
                            workspace.toggleSplit(for: host)
                        } label: {
                            Image(systemName: "rectangle.split.2x1")
                        }
                        .workspaceButtonStyle()
                        .help("Toggle Split (⌘D)")
                        .accessibilityLabel("Toggle Split")
                    }
                    detachControl(primary)
                }
            }
        }
        .frame(height: 43)
    }

    @ViewBuilder private func detachControl(_ primary: TerminalSession) -> some View {
        if let secondary = workspace.secondary(for: host) {
            Menu("Detach to New Window", systemImage: "arrow.up.right.square") {
                Button("Left Terminal") { detach(primary) }
                Button("Right Terminal") { detach(secondary) }
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            .help("Detach to New Window")
        } else {
            Button("Detach to New Window", systemImage: "arrow.up.right.square") { detach(primary) }
                .labelStyle(.iconOnly)
                .workspaceButtonStyle()
                .help("Detach to New Window")
        }
    }

    private func tab(_ session: TerminalSession, active: Bool) -> some View {
        HStack(spacing: 7) {
            Button {
                workspace.select(session)
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(session.state == .running ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(session.title)
                        .font(.caption.weight(active ? .semibold : .regular))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .help(session.title)
            Button {
                close(session)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 17)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(session.title)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 28)
        .fixedSize(horizontal: true, vertical: false)
        .workspaceControlSurface(tint: active ? accentColor.opacity(0.2) : nil, interactive: true)
        .contextMenu {
            Button("Detach to New Window", systemImage: "arrow.up.right.square") { detach(session) }
            Button("Add to Terminal Workbench") { workspace.showTerminalWorkbench(adding: session) }
        }
    }
}

struct TerminalPane: View {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    let session: TerminalSession
    let theme: TerminalTheme
    var focusesOnMount = false
    let reconnect: () -> Void

    private let inset: CGFloat = 8
    private let cornerRadius: CGFloat = 15

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: cornerRadius, style: .circular) }
    private var terminalCornerRadius: CGFloat { cornerRadius - inset }
    private var blendsWithWorkspace: Bool { usesTranslucency && contrast == .standard }

    private var backgroundOpacity: CGFloat {
        guard blendsWithWorkspace else { return 1 }
        let sameAppearance = (theme.appearance == .dark) == (colorScheme == .dark)
        return sameAppearance ? 0.76 : 0.91
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let view = session.view {
                    TerminalSurface(terminal: view, backgroundOpacity: backgroundOpacity,
                                    cornerRadius: terminalCornerRadius, focusesOnMount: focusesOnMount)
                        .id(ObjectIdentifier(view))
                } else {
                    Color.clear
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(inset)
                .background { panelBackground }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(.quaternary, lineWidth: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            if session.usesMosh || session.host.kind == .serial || session.message != nil || session.state != .running {
                HStack(spacing: 8) {
                    if session.usesMosh {
                        Text(verbatim: "Mosh · UDP").foregroundStyle(.secondary)
                    } else if session.host.kind == .serial {
                        Text(session.host.serial.summary).foregroundStyle(.secondary)
                    }
                    if let message = session.message {
                        Text(message).lineLimit(1).foregroundStyle(.secondary).help(message)
                    }
                    Spacer(minLength: 0)
                    if session.state != .running {
                        Text(session.state.label).foregroundStyle(.secondary)
                    }
                    if session.state == .ended {
                        Button("Reconnect", action: reconnect)
                            .workspaceButtonStyle()
                    }
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .frame(height: 33)
            }
        }
    }

    @ViewBuilder private var panelBackground: some View {
        let tint = Color(nsColor: theme.background.nativeColor)
        if blendsWithWorkspace {
            Rectangle().fill(.regularMaterial)
                .overlay {
                    // Match the terminal tint in the surrounding padding.
                    TerminalMargin(inset: inset, cornerRadius: terminalCornerRadius)
                        .fill(tint.opacity(backgroundOpacity), style: FillStyle(eoFill: true))
                }
        } else {
            tint
        }
    }
}

private struct TerminalMargin: Shape {
    let inset: CGFloat
    let cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRoundedRect(in: rect.insetBy(dx: inset, dy: inset),
                            cornerSize: CGSize(width: cornerRadius, height: cornerRadius), style: .circular)
        return path
    }
}

struct TerminalPreferencesObserver: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let workspace: WorkspaceModel

    private var preferences: AppPreferences { workspace.preferences }

    private var theme: TerminalTheme {
        let appearance = preferences.terminalThemes.activeAppearance(for: colorScheme == .dark ? .dark : .light)
        return preferences.terminalThemes.theme(for: appearance)
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: theme, initial: true) { _, theme in workspace.applyTerminalTheme(theme) }
            .onChange(of: preferences.terminalFont, initial: true) { _, font in workspace.applyTerminalFont(font) }
            .onChange(of: preferences.terminalCursor, initial: true) { _, cursor in workspace.applyTerminalCursor(cursor) }
            .onChange(of: preferences.terminalRenderingMode, initial: true) { _, mode in workspace.applyTerminalRenderingMode(mode) }
            .onChange(of: preferences.terminalBackspaceSendsControlH, initial: true) { _, sendsControlH in
                workspace.applyTerminalBackspaceBehavior(sendsControlH: sendsControlH)
            }
            .onChange(of: preferences.terminalScrollback) { _, _ in workspace.updateTerminalScrollback() }
    }
}
