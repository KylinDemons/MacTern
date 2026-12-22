import AppKit
import SwiftUI

struct WorkspaceView: View {
    private enum SidebarDestination: Hashable {
        case host(HostProfile.ID, WorkspaceSection)
        case workbench
        case utility(WorkspaceSection)

        var section: WorkspaceSection {
            switch self {
            case .host(_, let section), .utility(let section): section
            case .workbench: .terminalWorkbench
            }
        }
    }

    private struct PowerRequest {
        let host: HostProfile
        let action: SSHPowerAction
    }

    private enum PowerPrompt {
        case confirm(PowerRequest)
        case retry(PowerRequest)
        case failed(String)
        case unconfirmed

        var title: LocalizedStringResource {
            switch self {
            case .confirm(let request): request.action.confirmationTitle(hostName: request.host.name)
            case .retry, .failed: "Power Action Failed"
            case .unconfirmed: "Power Action Unconfirmed"
            }
        }
    }

    @Bindable var workspace: WorkspaceModel
    let preferences: AppPreferences
    @Binding var sidebarVisibility: NavigationSplitViewVisibility
    let needsInitialSetup: Bool
    let onHide: (NSWindow) -> Void
    let onClose: () -> Void
    @Environment(\.openWindow) private var openWindow
    @AppStorage("localMonitorRefreshInterval") private var localMonitorRefreshInterval = MonitorRefreshInterval.fiveSeconds
    @AppStorage("showsConnectionSummary") private var showsConnectionSummary = true
    @State private var confirmsClearingConnectionData = false
    @State private var pendingDeletion: HostProfile?
    @State private var pendingClose: (() -> Void)?
    @State private var expandedHosts: Set<HostProfile.ID> = [HostProfile.local.id]
    @State private var powerMenu = SSHPowerMenu()
    @State private var powerPrompt: PowerPrompt?
    @State private var isPerformingPowerAction = false

    private var host: HostProfile { workspace.host }
    private var accentTint: Color? { preferences.accentColor.tint }
    private var showsLocalOverview: Bool { host.kind == .local && workspace.section == .overview }
    private var showsUtility: Bool { WorkspaceSection.utilities.contains(workspace.section) }
    private var activeDestination: SidebarDestination {
        if workspace.section == .terminalWorkbench { return .workbench }
        if showsUtility { return .utility(workspace.section) }
        return .host(host.id, workspace.section)
    }

    private var navigationTitle: String {
        guard case .host = activeDestination else { return workspace.section.title }
        if host.kind == .local { return host.name }
        return String(localized: "Remote Host Connection")
    }

    var body: some View {
        Group {
            if needsInitialSetup {
                Color(nsColor: .windowBackgroundColor)
            } else {
                workspaceContent
            }
        }
        .background {
            WorkspaceWindowHandler(shouldClose: { !needsInitialSetup && shouldCloseWindow($0) }, didClose: onClose,
                                   sshDisconnection: workspace.sshDisconnection,
                                   acknowledgeSSHDisconnection: workspace.acknowledgeSSHDisconnection)
        }
    }

    private var workspaceContent: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            sidebar
                .navigationTitle("MacTern")
                .navigationSplitViewColumnWidth(min: 178, ideal: 228, max: 310)
        } detail: {
            VStack(spacing: 0) {
                if case .host = activeDestination { header }
                activeWorkspace
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background {
                Color(nsColor: .textBackgroundColor)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            }
            .navigationTitle(navigationTitle)
            .alert(Text(powerPrompt?.title ?? "Power"), isPresented: Binding(
                get: { powerPrompt != nil }, set: { if !$0 { powerPrompt = nil } }
            ), presenting: powerPrompt, actions: powerPromptActions, message: powerPromptMessage)
        }
        .onAppear { workspace.start() }
        .modifier(TerminalPreferencesObserver(workspace: workspace))
        .task { await workspace.localTraffic.poll() }
        .sheet(item: $workspace.editor, onDismiss: workspace.finishConnectionEditor) { draft in
            ConnectionEditor(draft: draft, store: workspace.store, save: workspace.save)
        }
        .sheet(item: $workspace.sshDiagnostics, onDismiss: {
            DispatchQueue.main.async { workspace.openQueuedWorkbenchTerminals() }
        }) { presentation in
            SSHConnectionDetails(connection: presentation.connection, dismissOnSuccess: presentation.dismissOnSuccess)
                .id(presentation.id)
        }
        .sheet(isPresented: $workspace.showsCredentialUnlock, onDismiss: workspace.finishCredentialUnlock) {
            CredentialPasswordSheet(purpose: .unlock, notice: workspace.credentialUnlockNotice,
                                    action: workspace.store.unlockCredentialVault)
        }
        .alert("MacTern", isPresented: $workspace.showsConnectionLoadIssue) {
            Button("Ignore", role: .cancel) {}
            Button("Clear Local Data", role: .destructive) { confirmsClearingConnectionData = true }
        } message: {
            Text(workspace.store.loadIssue ?? "")
        }
        .alert("MacTern", isPresented: $confirmsClearingConnectionData) {
            Button("No", role: .cancel) {}
            Button("Yes", role: .destructive, action: workspace.store.clearUnreadableProfiles)
        } message: {
            Text("Clear local data to fix this issue? This will remove all saved connections. Proceed with caution.")
        }
        .alert("MacTern", isPresented: Binding(
            get: { workspace.problem != nil },
            set: { if !$0 { workspace.problem = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(workspace.problem ?? "")
        }
        .onChange(of: workspace.problem) { _, problem in
            if problem == nil { workspace.openQueuedWorkbenchTerminals() }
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
                case .workbench: workspace.showTerminalWorkbench()
                case .utility(let section): workspace.showUtility(section)
                }
            }
        )) {
            Label {
                Text(WorkspaceSection.terminalWorkbench.title)
            } icon: {
                SidebarIcon(systemName: WorkspaceSection.terminalWorkbench.icon)
            }
            .sidebarRowAccent(accentTint, selected: activeDestination == .workbench)
            .tag(SidebarDestination.workbench)
            Section("On This Mac") {
                hostGroup(.local)
            }
            Section("Connections") {
                ForEach(workspace.store.profiles) { profile in
                    if profile.kind == .ssh {
                        sshHostGroup(profile)
                    } else {
                        hostGroup(profile)
                    }
                }
            }
            Section("Utilities") {
                ForEach(WorkspaceSection.utilities) { section in
                    let destination = SidebarDestination.utility(section)
                    Label {
                        Text(section.title)
                    } icon: {
                        SidebarIcon(systemName: section.icon)
                    }
                    .sidebarRowAccent(accentTint, selected: destination == activeDestination)
                    .tag(destination)
                }
            }
        }
        .listStyle(.sidebar)
        .sidebarSelectionAppearance(accentTint)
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

    private func sshHostGroup(_ profile: HostProfile) -> some View {
        let host = profile.resolvingJumpProfiles(in: workspace.store.profiles)
        let connected = workspace.sshConnection(for: host).isConnected
        let status: LocalizedStringKey = connected ? "Connected" : "Disconnected"
        let expanded = expandedHosts.contains(profile.id)
        return Group {
            Button {
                if expanded { expandedHosts.remove(profile.id) } else { expandedHosts.insert(profile.id) }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(connected ? Color.green : Color.red)
                        .frame(width: 7, height: 7)
                    Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 11)
                    hostLabel(profile)
                }
                .padding(.leading, -9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(profile.name)
            .accessibilityValue(Text(status))
            .accessibilityHint(expanded ? Text("Collapse") : Text("Expand"))
            .help(Text(status))
            .contextMenu { hostMenu(profile) }
            if expanded {
                hostSections(profile, indentation: 31)
            }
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
            hostSections(profile)
        } label: {
            hostLabel(profile)
                .accessibilityValue(profile.kind.title)
                .contextMenu { hostMenu(profile) }
        }
    }

    private func hostSections(_ profile: HostProfile, indentation: CGFloat = 0) -> some View {
        let destinations = workspace.sections(for: profile).map { SidebarDestination.host(profile.id, $0) }
        let platform = profile.kind == .ssh
            ? workspace.sshConnection(for: profile.resolvingJumpProfiles(in: workspace.store.profiles)).capabilities?.platform
            : nil
        return ForEach(destinations, id: \.self) { destination in
            Label {
                Text(sectionTitle(destination.section, platform: platform))
            } icon: {
                SidebarIcon(systemName: destination.section.icon)
            }
            .padding(.leading, indentation)
            .sidebarRowAccent(accentTint, selected: destination == activeDestination)
            .tag(destination)
        }
    }

    private func sectionTitle(_ section: WorkspaceSection, platform: SSHPlatform?) -> String {
        if case .system(let tool) = section { return tool.title(for: platform ?? .unknown) }
        return section.title
    }

    private func hostLabel(_ profile: HostProfile) -> some View {
        Label {
            Text(profile.name).lineLimit(1)
        } icon: {
            SidebarIcon(systemName: profile.kind.icon)
        }
    }

    @ViewBuilder private func hostMenu(_ profile: HostProfile) -> some View {
        Button(profile.kind == .local ? String(localized: "New Terminal") : String(localized: "Connect")) {
            workspace.showHost(profile.id)
            workspace.openCurrentTerminal()
        }
        if workspace.canDisconnect(profile) {
            Button("Disconnect") { workspace.disconnect(profile) }
        }
        if profile.kind != .local {
            Button("Edit Connection…") { workspace.edit(profile) }
            Divider()
            Button("Remove Connection…", role: .destructive) { pendingDeletion = profile }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: host.kind.icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.appAccent)
                .frame(width: 43, height: 43)
                .background(.appAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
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
                if host.kind == .ssh { powerButton }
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

    private var powerButton: some View {
        let connection = workspace.sshConnection(for: host)
        return Button {
            let target = host
            if let action = powerMenu.open() {
                powerPrompt = .confirm(PowerRequest(host: target, action: action))
            }
        } label: {
            Image(systemName: "power")
        }
        .workspaceButtonStyle()
        .background {
            SSHPowerMenuAnchor(menu: powerMenu)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .help("Power")
        .accessibilityLabel("Power")
        .disabled(!connection.isConnected || isPerformingPowerAction
            || !(connection.capabilities?.platform == .macOS || connection.capabilities?.platform == .linux))
    }

    @ViewBuilder
    private func powerPromptActions(_ prompt: PowerPrompt) -> some View {
        switch prompt {
        case .confirm(let request):
            Button("Cancel", role: .cancel) {}
            Button(role: .destructive) {
                Task { performPowerAction(request, asAdministrator: false) }
            } label: {
                Text(request.action.title)
            }
        case .retry(let request):
            Button("No", role: .cancel) {}
            Button("Yes", role: .destructive) {
                Task { performPowerAction(request, asAdministrator: true) }
            }
        case .failed, .unconfirmed:
            Button("OK", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func powerPromptMessage(_ prompt: PowerPrompt) -> some View {
        switch prompt {
        case .confirm(let request): Text(request.action.warning)
        case .retry(let request): Text("Retry the power action on \(request.host.name) as administrator?")
        case .failed(let message): Text(verbatim: message)
        case .unconfirmed: Text(SSHPowerFailure.unconfirmed.localizedDescription)
        }
    }

    private func performPowerAction(_ request: PowerRequest, asAdministrator: Bool) {
        guard !isPerformingPowerAction,
              let current = workspace.store.profiles.first(where: { $0.id == request.host.id })?
                  .resolvingJumpProfiles(in: workspace.store.profiles),
              OpenSSH.profileIdentity(current) == OpenSSH.profileIdentity(request.host),
              workspace.sshConnection(for: current).isConnected else { return }

        if asAdministrator {
            guard current.sudoPasswordID != nil else {
                powerPrompt = .failed(SSHPowerFailure.missingAdministratorPassword.localizedDescription)
                return
            }
            if workspace.store.storageMode == .encryptedVault, !workspace.store.vaultUnlocked {
                workspace.requestCredentialUnlock { performPowerAction(request, asAdministrator: true) }
                return
            }
        }

        isPerformingPowerAction = true
        Task {
            defer { isPerformingPowerAction = false }
            do {
                if asAdministrator { try workspace.checkSSHCredentialStorage() }
                try await workspace.ssh.performPowerAction(request.action, on: current, asAdministrator: asAdministrator)
            } catch SSHPowerFailure.permissionDenied where !asAdministrator {
                powerPrompt = .retry(request)
            } catch SSHPowerFailure.unconfirmed {
                powerPrompt = .unconfirmed
            } catch {
                powerPrompt = .failed(error.localizedDescription)
            }
        }
    }

    private var disconnectedToolDescription: LocalizedStringResource? {
        switch workspace.section {
        case .monitor: "Monitor the host in real time"
        case .ports: "View host ports"
        case .system(.containers): "Manage containers and images"
        case .system(.processes): "View host processes"
        case .system(.services): "View system services"
        case .system(.firewall): "View and manage firewall rules"
        case .system(.journal): "View system logs"
        default: nil
        }
    }

    private var hostIdentity: some View {
        VStack(alignment: .leading, spacing: 3) {
            if host.kind == .local {
                hostName
            } else {
                connectionSummaryButton
            }
            if host.kind == .local || showsConnectionSummary {
                let summary = hostSummary
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(host.kind == .local ? 1 : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(String(summary.characters))
            }
        }
    }

    private var hostName: some View {
        Text(host.name)
            .font(.title3.weight(.semibold))
            .lineLimit(1)
    }

    private var connectionSummaryButton: some View {
        let title = showsConnectionSummary
            ? String(localized: "Hide Connection Summary")
            : String(localized: "Show Connection Summary")
        return Button {
            showsConnectionSummary.toggle()
        } label: {
            hostName
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(title))
        .help(title)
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
        if host.kind == .ssh, let description = disconnectedToolDescription {
            let connection = workspace.sshConnection(for: host)
            if !connection.isConnected {
                ContentUnavailableView {
                    Label(workspace.section.title, systemImage: workspace.section.icon)
                } description: {
                    Text(description)
                } actions: {
                    Button("Connect") { workspace.connectSSH(for: host) }
                        .workspaceButtonStyle(prominent: true)
                }
            } else if connection.capabilities == nil || connection.pendingSections.contains(workspace.section) {
                ProgressView("Checking available host features…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let capabilities = connection.capabilities,
                      !capabilities.supports(workspace.section) {
                ContentUnavailableView {
                    Label(sectionTitle(workspace.section, platform: capabilities.platform), systemImage: workspace.section.icon)
                } description: {
                    Text("This feature is unavailable for the current SSH connection.")
                }
            } else {
                selectedWorkspace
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
            TerminalWorkspace(workspace: workspace, host: host, close: requestTerminalClose) { session in
                detach(session, from: .host)
            }
        case .terminalWorkbench:
            let model = workspace.terminalWorkbench
            TerminalWorkbench(workspace: workspace, model: model, close: requestTerminalClose,
                              detach: { detach($0, from: .workbench(model)) },
                              switchToSeparateWindow: {
                                  let openWindow = openWindow
                                  workspace.detachWorkbench { openWindow(id: "main") }
                              })
                .id(ObjectIdentifier(model))
        case .files:
            if host.kind == .ssh {
                let connection = workspace.sshConnection(for: host)
                FileWorkspace(host: host, workspace: workspace, preferences: preferences, capabilities: connection.capabilities)
                    .id(connection.isConnected)
                    .id(host)
            }
        case .monitor:
            if host.kind == .local {
                MonitorDashboard(history: workspace.localMonitor, source: .mac(workspace.localTraffic),
                                 refreshInterval: $localMonitorRefreshInterval)
                    .task(id: localMonitorRefreshInterval) {
                        await workspace.localMonitor.poll(.local, using: workspace.ssh,
                                                          interval: localMonitorRefreshInterval.duration)
                    }
            } else if let platform = workspace.sshConnection(for: host).capabilities?.platform {
                MonitorWorkspace(host: host, ssh: workspace.ssh, history: workspace.history(for: host), platform: platform)
                    .id(platform)
                    .id(host)
            }
        case .ports:
            if host.kind == .local {
                PortWorkspace(target: .local)
            } else if let capabilities = workspace.sshConnection(for: host).capabilities {
                PortWorkspace(target: .ssh(host, workspace.ssh, capabilities))
                    .id(capabilities.platform)
                    .id(host)
            }
        case .processes:
            LocalProcessWorkspace(model: workspace.localProcesses)
        case .lanScanner:
            LANScanWorkspace()
        case .portScanner:
            PortScanWorkspace()
        case .connectivity:
            ConnectivityWorkspace()
        case .natTypeDetector:
            NATTypeWorkspace()
        case .iperf3:
            Iperf3Workspace()
        case .subnetCalculator:
            SubnetWorkspace()
        case .macAddressAnalyzer:
            MACAddressWorkspace()
        case .fileChecksum:
            FileChecksumWorkspace()
        case .dockerCompose:
            DockerComposeWorkspace()
        case .system(let tool):
            if host.kind == .ssh, let capabilities = workspace.sshConnection(for: host).capabilities {
                switch tool {
                case .containers:
                    let model = workspace.containerWorkspace(for: host, capabilities: capabilities)
                    ContainerWorkspace(model: model) { title, command in
                        workspace.openRemoteProgram(for: host, title: title, command: command)
                    }
                    .onChange(of: capabilities.reachableContainerEngines, initial: true) { _, engines in
                        model.updateReachableEngines(engines)
                    }
                    .id(host)
                case .processes where capabilities.platform != .windows:
                    RemoteProcessWorkspace(host: host, ssh: workspace.ssh, capabilities: capabilities)
                        .id(host)
                case .services where capabilities.platform == .linux:
                    ServiceWorkspace(manager: ServiceManager(shell: SSHRemoteShell(host: host, ssh: workspace.ssh)))
                        .id(host)
                case .firewall:
                    FirewallWorkspace(manager: FirewallManager(shell: SSHRemoteShell(host: host, ssh: workspace.ssh)),
                                      capabilities: capabilities, workspace: workspace)
                        .id(host)
                case .journal where capabilities.platform == .linux:
                    SystemJournalWorkspace(shell: SSHRemoteShell(host: host, ssh: workspace.ssh),
                                           capabilities: capabilities)
                        .id(host)
                case .services, .journal, .processes:
                    SSHSystemOutput(host: host, ssh: workspace.ssh, tool: tool, capabilities: capabilities)
                        .id(tool)
                        .id(capabilities.platform)
                        .id(host)
                }
            }
        }
    }

    private func shouldCloseWindow(_ window: NSWindow) -> Bool {
        guard pendingClose == nil, window.attachedSheet == nil else { return false }
        if preferences.mainWindowCloseBehavior == .keepRunning {
            onHide(window)
            return false
        }

        let quit: () -> Void = {
            // Leave the window open if an unsaved editor cancels the quit request.
            Task { NSApp.terminate(nil) }
        }
        if workspace.sessions.contains(where: { $0.state.isOpen }) {
            pendingClose = quit
        } else {
            quit()
        }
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

    private func detach(_ session: TerminalSession, from origin: DetachedTerminalWindow.Origin) {
        let openWindow = openWindow
        workspace.detach(session, from: origin) { openWindow(id: "main") }
    }
}

private struct WorkspaceWindowHandler: NSViewRepresentable {
    let shouldClose: (NSWindow) -> Bool
    let didClose: () -> Void
    let sshDisconnection: SSHDisconnectionNotice?
    let acknowledgeSSHDisconnection: (UUID, Bool) -> Void

    func makeNSView(context: Context) -> WindowHost {
        WindowHost()
    }

    func updateNSView(_ view: WindowHost, context: Context) {
        view.shouldClose = shouldClose
        view.didClose = didClose
        view.installDelegate()
        view.presentSSHDisconnection(sshDisconnection, acknowledge: acknowledgeSSHDisconnection)
    }

    final class WindowHost: NSView, NSWindowDelegate {
        private weak var delegatedWindow: NSWindow?
        private weak var originalDelegate: (any NSWindowDelegate)?
        private var presentingSSHDisconnection = false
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

        func presentSSHDisconnection(_ notice: SSHDisconnectionNotice?, acknowledge: @escaping (UUID, Bool) -> Void) {
            guard let notice, let window, !presentingSSHDisconnection else { return }
            presentingSSHDisconnection = true
            Task {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "“\(notice.hostName)” disconnected.")
                alert.addButton(withTitle: String(localized: "OK"))
                alert.addButton(withTitle: String(localized: "Don't Show Again This Session"))
                let response = await alert.beginSheetModal(for: window)
                presentingSSHDisconnection = false
                acknowledge(notice.id, response == .alertSecondButtonReturn)
            }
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
