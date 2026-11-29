import SwiftUI

struct WorkspaceView: View {
    @Bindable var workspace: WorkspaceModel
    let preferences: AppPreferences
    @Binding var sidebarVisibility: NavigationSplitViewVisibility
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("localMonitorRefreshInterval") private var localMonitorRefreshInterval = LocalMonitorRefreshInterval.fiveSeconds
    @State private var pendingDeletion: HostProfile?

    private var host: HostProfile { workspace.host }
    private var showsLocalOverview: Bool { host.kind == .local && workspace.section == .overview }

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
                header
                activeWorkspace
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                WorkspaceBar(
                    sections: WorkspaceSection.available(for: host.kind),
                    selection: workspace.section,
                    select: workspace.showSection
                )
            }
            .background { WorkspaceBackdrop() }
            .navigationTitle(host.name)
        }
        .onAppear { workspace.start() }
        .onChange(of: terminalTheme, initial: true) { _, theme in workspace.applyTerminalTheme(theme) }
        .onChange(of: preferences.terminalFont, initial: true) { _, font in workspace.applyTerminalFont(font) }
        .task { await workspace.localTraffic.poll() }
        .sheet(item: $workspace.editor) { draft in
            ConnectionEditor(draft: draft, save: workspace.save)
        }
        .alert("MacTern", isPresented: Binding(
            get: { workspace.problem != nil },
            set: { if !$0 { workspace.problem = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(workspace.problem ?? "")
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
        List(selection: Binding(get: { workspace.selection }, set: workspace.showHost)) {
            Section("On This Mac") {
                row(.local)
            }
            Section("Connections") {
                ForEach(workspace.store.profiles) { profile in row(profile) }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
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

    private func row(_ profile: HostProfile) -> some View {
        Label {
            Text(profile.name).lineLimit(1)
        } icon: {
            Image(systemName: profile.kind.icon)
        }
        .tag(profile.id)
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

    @ViewBuilder private var header: some View {
        if showsLocalOverview {
            localOverviewHeader
        } else {
            connectionHeader
        }
    }

    private var localOverviewHeader: some View {
        HStack(spacing: 12) {
            Label {
                hostIdentity
            } icon: {
                Image(systemName: host.kind.icon)
                    .font(.title2)
                    .foregroundStyle(.tint)
            }
            Spacer(minLength: 8)
            Label("\(host.kind.title) · \(NSUserName())", systemImage: "person.crop.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Connection")
        }
        .padding(.horizontal, 21)
        .padding(.vertical, 13)
    }

    private var connectionHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: host.kind.icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 43, height: 43)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)

            hostIdentity
            Spacer(minLength: 14)

            if host.kind != .local {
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

    private var hostIdentity: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(host.name)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
            Text(host.endpoint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder private var activeWorkspace: some View {
        switch workspace.section {
        case .overview:
            if host.kind == .local {
                LocalOverview()
            } else {
                ConnectionOverview(workspace: workspace, host: host)
                    .id(host)
            }
        case .terminal:
            TerminalWorkspace(workspace: workspace, host: host)
        case .files:
            if host.kind == .ssh {
                FileWorkspace(client: SFTPClient(host: host, ssh: workspace.ssh))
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
        case .system(let tool):
            if host.kind == .ssh {
                SystemWorkspace(host: host, ssh: workspace.ssh, tool: tool)
                    .id(tool)
                    .id(host)
            }
        }
    }
}
