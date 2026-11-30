import SwiftUI

struct TerminalWorkspace: View {
    let workspace: WorkspaceModel
    let host: HostProfile
    let close: (TerminalSession) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let first = workspace.primary(for: host) {
                toolbar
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
                    } else {
                        Text("Open a terminal session for \(host.name).")
                    }
                } actions: {
                    Button(host.kind == .local ? String(localized: "Open Terminal") : String(localized: "Connect")) {
                        workspace.openTerminal(for: host)
                    }
                    .workspaceButtonStyle(prominent: true)
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private func pane(_ session: TerminalSession) -> some View {
        TerminalPane(session: session, background: workspace.terminalTheme.background) {
            workspace.reconnect(session, to: host)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                WorkspaceControlGroup {
                    HStack(spacing: 6) {
                        ForEach(workspace.terminals(for: host)) { session in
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
                }
            }
        }
        .frame(height: 43)
    }

    private func tab(_ session: TerminalSession, active: Bool) -> some View {
        HStack(spacing: 7) {
            Button {
                workspace.select(session)
                session.view.window?.makeFirstResponder(session.view)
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
        .workspaceControlSurface(tint: active ? Color.accentColor.opacity(0.2) : nil, interactive: true)
    }
}

private struct TerminalPane: View {
    let session: TerminalSession
    let background: TerminalColor
    let reconnect: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            TerminalSurface(terminal: session.view)
                .id(ObjectIdentifier(session.view))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(8)
                .background(Color(nsColor: background.nativeColor), in: RoundedRectangle(cornerRadius: 15))
                .clipShape(RoundedRectangle(cornerRadius: 15))
            HStack(spacing: 8) {
                Text(session.host.kind.title.uppercased())
                    .font(.caption2.monospaced().weight(.semibold))
                if session.host.kind == .serial {
                    Text(session.host.serial.summary).foregroundStyle(.secondary)
                }
                if let message = session.message {
                    Text(message).lineLimit(1).foregroundStyle(.secondary).help(message)
                }
                Spacer(minLength: 0)
                Text(session.state.label).foregroundStyle(.secondary)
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
