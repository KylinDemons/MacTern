import AppKit
import SwiftUI

struct WorkspaceView: View {
    private enum SidebarDestination: Hashable {
        case host(HostProfile.ID, WorkspaceSection)
        case utility(WorkspaceSection)
    }

    @Bindable var workspace: WorkspaceModel
    let preferences: AppPreferences
    @Binding var sidebarVisibility: NavigationSplitViewVisibility
    let onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("localMonitorRefreshInterval") private var localMonitorRefreshInterval = LocalMonitorRefreshInterval.fiveSeconds
    @State private var pendingDeletion: HostProfile?
    @State private var pendingClose: (() -> Void)?
    @State private var expandedHosts: Set<HostProfile.ID> = [HostProfile.local.id]

    private var host: HostProfile { workspace.host }
    private var showsLocalOverview: Bool { host.kind == .local && workspace.section == .overview }
    private var showsUtility: Bool { WorkspaceSection.utilities.contains(workspace.section) }
    private var activeDestination: SidebarDestination {
        if showsUtility { return .utility(workspace.section) }
        return .host(host.id, workspace.section)
    }

    private var terminalTheme: TerminalTheme {
        let appearance = preferences.terminalThemes.activeAppearance(for: colorScheme == .dark ? .dark : .light)
        return preferences.terminalThemes.theme(for: appearance)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            sidebar
                .navigationTitle("MacTern")
                .navigationSplitViewColumnWidth(min: 178, ideal: 228, max: 310)
        } detail: {
            VStack(spacing: 0) {
                if !showsUtility { header }
                activeWorkspace
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background {
                Color(nsColor: .textBackgroundColor)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            }
            .navigationTitle(showsUtility ? workspace.section.title : host.name)
        }
        .background {
            WindowCloseHandler(shouldClose: shouldCloseWindow, didClose: onClose)
        }
        .onAppear { workspace.start() }
        .onChange(of: terminalTheme, initial: true) { _, theme in workspace.applyTerminalTheme(theme) }
        .onChange(of: preferences.terminalFont, initial: true) { _, font in workspace.applyTerminalFont(font) }
        .onChange(of: preferences.terminalCursor, initial: true) { _, cursor in workspace.applyTerminalCursor(cursor) }
        .onChange(of: preferences.terminalBackspaceSendsControlH) { _, sendsControlH in
            workspace.applyTerminalBackspaceBehavior(sendsControlH: sendsControlH)
        }
        .onChange(of: preferences.terminalScrollback) { _, _ in workspace.updateTerminalScrollback() }
        .task { await workspace.localTraffic.poll() }
        .sheet(item: $workspace.editor, onDismiss: workspace.finishConnectionEditor) { draft in
            ConnectionEditor(draft: draft, profiles: workspace.store.profiles, save: workspace.save)
        }
        .sheet(item: $workspace.sshDiagnostics) { presentation in
            SSHConnectionDetails(connection: presentation.connection, dismissOnSuccess: presentation.dismissOnSuccess)
        }
        .sheet(isPresented: $workspace.showsCredentialUnlock, onDismiss: workspace.finishCredentialUnlock) {
            CredentialPasswordSheet(purpose: .unlock, notice: workspace.credentialUnlockNotice,
                                    action: workspace.store.unlockCredentialVault)
        }
        .alert("MacTern", isPresented: Binding(
            get: { workspace.problem != nil },
            set: { if !$0 { workspace.problem = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(workspace.problem ?? "")
        }
        .alert("Terminal processes are still running. Are you sure you want to close?", isPresented: Binding(
            get: { pendingClose != nil },
            set: { if !$0 { pendingClose = nil } }
        ), presenting: pendingClose) { close in
            Button("Cancel", role: .cancel) {}
            Button("Confirm", role: .destructive, action: close)
        } message: { _ in
            Text("Closing will interrupt the processes running in the terminal.")
        }
        .confirmationDialog(
            pendingDeletion.map { String(localized: "Remove \($0.name)?") }
                ?? String(localized: "Remove this connection?"),
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            titleVisibility: .visible,
            presenting: pendingDeletion
        ) { profile in
            Button("Remove Connection", role: .destructive) { workspace.remove(profile) }
        } message: { _ in
            Text("This removes the saved profile and closes its open terminal sessions.")
        }
    }

    private var sidebar: some View {
        List(selection: Binding<SidebarDestination?>(
            get: { activeDestination },
            set: { destination in
                guard let destination, destination != activeDestination else { return }
                switch destination {
                case .host(let hostID, let section): workspace.showHost(hostID, section: section)
                case .utility(let section): workspace.showUtility(section)
                }
            }
        )) {
            Section("On This Mac") {
                hostGroup(.local)
            }
            Section("Connections") {
                ForEach(workspace.store.profiles) { profile in hostGroup(profile) }
            }
            Section("Utilities") {
                ForEach(WorkspaceSection.utilities) { section in
                    Label(section.title, systemImage: section.icon)
                        .tag(SidebarDestination.utility(section))
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: activeDestination) { _, destination in
            if case .host(let hostID, _) = destination { expandedHosts.insert(hostID) }
        }
        .workspaceBottomBar {
            HStack {
                Button("New Connection…", systemImage: "plus", action: workspace.addConnection)
                    .labelStyle(.titleAndIcon)
                    .workspaceButtonStyle()
                    .controlSize(.regular)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private func hostGroup(_ profile: HostProfile) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedHosts.contains(profile.id) },
            set: { isExpanded in
                if isExpanded {
                    expandedHosts.insert(profile.id)
                } else {
                    expandedHosts.remove(profile.id)
                }
            }
        )) {
            ForEach(WorkspaceSection.available(for: profile.kind)) { section in
                Label(section.title, systemImage: section.icon)
                    .tag(SidebarDestination.host(profile.id, section))
            }
        } label: {
            Label {
                Text(profile.name).lineLimit(1)
            } icon: {
                Image(systemName: profile.kind.icon)
            }
            .accessibilityValue(profile.kind.title)
            .contextMenu {
                Button(profile.kind == .local ? String(localized: "New Terminal") : String(localized: "Connect")) {
                    workspace.showHost(profile.id)
                    workspace.openCurrentTerminal()
                }
                if profile.kind != .local {
                    Button("Edit Connection…") { workspace.edit(profile) }
                    Divider()
                    Button("Remove Connection…", role: .destructive) { pendingDeletion = profile }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: host.kind.icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 43, height: 43)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)

            hostIdentity
            Spacer(minLength: 14)

            if showsLocalOverview {
                Label("\(host.kind.title) · \(NSUserName())", systemImage: "person.crop.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("Connection")
            } else if host.kind != .local {
                if host.kind == .ssh, workspace.store.storageMode == .encryptedVault, !workspace.store.vaultUnlocked {
                    Button("Unlock Vault…") { workspace.requestCredentialUnlock() }
                        .workspaceButtonStyle()
                        .disabled(workspace.store.isCredentialStorageBusy)
                }
                Button {
                    workspace.edit(host)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .workspaceButtonStyle()
                .help("Edit Connection")
                .accessibilityLabel("Edit Connection")
            }
        }
        .padding(.horizontal, 21)
        .padding(.top, 13)
        .padding(.bottom, 9)
    }

    private var isRemoteToolSection: Bool {
        switch workspace.section {
        case .files, .monitor, .system: true
        default: false
        }
    }

    private var hostIdentity: some View {
        let summary = hostSummary
        return VStack(alignment: .leading, spacing: 3) {
            Text(host.name)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(host.kind == .local ? 1 : 2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .help(String(summary.characters))
        }
    }

    private var hostSummary: AttributedString {
        let fields = host.connectionSummaryFields
        guard !fields.isEmpty else { return AttributedString(host.endpoint) }

        var summary = AttributedString()
        for (index, field) in fields.enumerated() {
            if index > 0 { summary += AttributedString(" · ") }
            var label = AttributedString(String(localized: "\(field.label): ",
                                                comment: "A connection summary label before its value."))
            label.font = .caption.bold()
            label.foregroundColor = .primary
            summary += label
            summary += AttributedString(field.value)
        }
        return summary
    }

    @ViewBuilder private var activeWorkspace: some View {
        if host.kind == .ssh, isRemoteToolSection, workspace.section != .files,
           !workspace.sshConnection(for: host).isConnected {
            ContentUnavailableView {
                Label(workspace.section.title, systemImage: workspace.section.icon)
            } description: {
                Text("Connect to the host to use its SSH tools.")
            } actions: {
                Button("Connect") { workspace.connectSSH(for: host) }
                    .workspaceButtonStyle(prominent: true)
            }
        } else {
            selectedWorkspace
        }
    }

    @ViewBuilder private var selectedWorkspace: some View {
        switch workspace.section {
        case .overview:
            switch host.kind {
            case .local:
                LocalOverview()
            case .ssh:
                SSHOverview(workspace: workspace, connection: workspace.sshConnection(for: host))
                    .id(host)
            case .serial, .telnet:
                ConnectionOverview(workspace: workspace, host: host)
                    .id(host)
            }
        case .terminal:
            TerminalWorkspace(workspace: workspace, host: host, close: requestTerminalClose)
        case .files:
            if host.kind == .ssh {
                FileWorkspace(host: host, workspace: workspace, iconStyle: preferences.fileIconStyle)
                    .id(host)
            }
        case .monitor:
            if host.kind == .local {
                LocalMonitorDashboard(history: workspace.localMonitor, traffic: workspace.localTraffic,
                                      refreshInterval: $localMonitorRefreshInterval)
                    .task(id: localMonitorRefreshInterval) {
                        await workspace.localMonitor.poll(.local, using: workspace.ssh, detailedLocal: true,
                                                          interval: localMonitorRefreshInterval.duration)
                    }
            } else {
                MonitorWorkspace(host: host, ssh: workspace.ssh, history: workspace.history(for: host))
                    .id(host)
            }
        case .ports:
            LocalPortWorkspace()
        case .processes:
            LocalProcessWorkspace(model: workspace.localProcesses)
        case .portScanner:
            PortScanWorkspace()
        case .natTypeDetector:
            NATTypeWorkspace()
        case .ipv4SubnetCalculator:
            IPv4SubnetWorkspace()
        case .fileChecksum:
            FileChecksumWorkspace()
        case .dockerCompose:
            DockerComposeWorkspace()
        case .system(let tool):
            if host.kind == .ssh {
                SystemWorkspace(host: host, ssh: workspace.ssh, tool: tool)
                    .id(tool)
                    .id(host)
            }
        }
    }

    private func shouldCloseWindow(_ window: NSWindow) -> Bool {
        guard pendingClose == nil, window.attachedSheet == nil else { return false }
        guard workspace.sessions.contains(where: { $0.state.isOpen }) else { return true }
        pendingClose = { [weak window] in window?.close() }
        return false
    }

    private func requestTerminalClose(_ session: TerminalSession) {
        guard pendingClose == nil else { return }
        if session.state.isOpen {
            pendingClose = { workspace.close(session) }
        } else {
            workspace.close(session)
        }
    }
}

private struct WindowCloseHandler: NSViewRepresentable {
    let shouldClose: (NSWindow) -> Bool
    let didClose: () -> Void

    func makeNSView(context: Context) -> WindowHost {
        WindowHost()
    }

    func updateNSView(_ view: WindowHost, context: Context) {
        view.shouldClose = shouldClose
        view.didClose = didClose
        view.installDelegate()
    }

    final class WindowHost: NSView, NSWindowDelegate {
        private weak var delegatedWindow: NSWindow?
        private weak var originalDelegate: (any NSWindowDelegate)?
        var shouldClose: ((NSWindow) -> Bool)?
        var didClose: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let delegatedWindow, delegatedWindow.delegate === self {
                delegatedWindow.delegate = originalDelegate
            }
            delegatedWindow = nil
            originalDelegate = nil
            // SwiftUI can install its delegate while attaching the root view.
            DispatchQueue.main.async { [weak self] in self?.installDelegate() }
        }

        func installDelegate() {
            guard let window, window.delegate !== self else { return }
            delegatedWindow = window
            originalDelegate = window.delegate
            window.delegate = self
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || originalDelegate?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if originalDelegate?.responds(to: selector) == true { return originalDelegate }
            return super.forwardingTarget(for: selector)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard originalDelegate?.windowShouldClose?(sender) != false else { return false }
            return shouldClose?(sender) ?? true
        }

        func windowWillClose(_ notification: Notification) {
            didClose?()
            originalDelegate?.windowWillClose?(notification)
        }
    }
}
