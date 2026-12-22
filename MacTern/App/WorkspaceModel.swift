import Foundation
import Observation

enum WorkspaceSection: Hashable, Identifiable {
    case connectivity
    case overview, terminal, terminalWorkbench, files, monitor, ports, processes, lanScanner, portScanner, natTypeDetector, iperf3, subnetCalculator, macAddressAnalyzer, fileChecksum, dockerCompose
    case system(SystemTool)

    var id: Self { self }

    var title: String {
        switch self {
        case .overview: String(localized: "Overview")
        case .terminal: String(localized: "Terminal")
        case .terminalWorkbench: String(localized: "Terminal Workbench")
        case .files: String(localized: "Files")
        case .monitor: String(localized: "Monitor")
        case .ports: String(localized: "Ports")
        case .processes: String(localized: "Processes")
        case .lanScanner: String(localized: "LAN Scan")
        case .portScanner: String(localized: "Port Scan")
        case .connectivity: String(localized: "Network Connectivity Test")
        case .natTypeDetector: String(localized: "NAT Type Test")
        case .iperf3: String(localized: "iperf3 Speed Test")
        case .subnetCalculator: String(localized: "Subnet Calculator")
        case .macAddressAnalyzer: String(localized: "MAC Address Analysis")
        case .fileChecksum: String(localized: "File Checksum")
        case .dockerCompose: String(localized: "Docker Compose Converter")
        case .system(let tool): tool.title(for: .unknown)
        }
    }

    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .terminal: "terminal"
        case .terminalWorkbench: "rectangle.split.2x2"
        case .files: "folder"
        case .monitor: "chart.xyaxis.line"
        case .ports: "network"
        case .processes: "list.bullet.rectangle"
        case .lanScanner: "dot.radiowaves.left.and.right"
        case .portScanner: "dot.scope"
        case .connectivity: "waveform.path"
        case .natTypeDetector: "point.3.filled.connected.trianglepath.dotted"
        case .iperf3: "speedometer"
        case .subnetCalculator: "point.3.connected.trianglepath.dotted"
        case .macAddressAnalyzer: "network.badge.shield.half.filled"
        case .fileChecksum: "doc.text.magnifyingglass"
        case .dockerCompose: "arrow.left.arrow.right.square"
        case .system(let tool): tool.icon
        }
    }

    static let utilities: [Self] = [
        .lanScanner, .portScanner, .connectivity, .natTypeDetector, .iperf3, .subnetCalculator, .macAddressAnalyzer, .fileChecksum, .dockerCompose,
    ]

    static func available(for kind: HostKind) -> [Self] {
        switch kind {
        case .local: [.overview, .terminal, .monitor, .ports, .processes]
        case .ssh: [.overview, .terminal, .files, .monitor, .ports] + SystemTool.allCases.map(Self.system)
        case .serial, .telnet: [.overview, .terminal]
        }
    }
}

struct ConnectionDraft: Identifiable {
    var profile: HostProfile
    let isNew: Bool

    var id: UUID { profile.id }
}

struct SSHDiagnosticsPresentation: Identifiable {
    let id = UUID()
    let connection: SSHWorkspaceConnection
    let dismissOnSuccess: Bool
}

struct SSHDisconnectionNotice: Identifiable {
    let id = UUID()
    let hostName: String
}

@MainActor @Observable
final class WorkspaceModel {
    let store = HostStore()
    let sshHostTrust = SSHHostTrustStore()
    let fileTasks = FileTaskCenter()
    let ssh: OpenSSH
    let localTraffic = MacTrafficHistory()
    let localMonitor = MonitorHistory()
    let localProcesses = LocalProcessModel()
    private(set) var terminalWorkbench = TerminalWorkbenchModel()

    private var selectedHostID = HostProfile.local.id
    private(set) var section = WorkspaceSection.overview {
        didSet {
            if section != .terminalWorkbench { terminalWorkbench.broadcastsInput = false }
        }
    }
    var editor: ConnectionDraft?
    var sshDiagnostics: SSHDiagnosticsPresentation?
    var showsCredentialUnlock = false
    var showsConnectionLoadIssue = false
    private(set) var credentialUnlockNotice: String?
    var problem: String?
    private(set) var sessions: [TerminalSession] = []
    private var detachedTerminals: [UUID: DetachedTerminalWindow] = [:]
    private var detachedWorkbenches: [DetachedWorkbenchWindow] = []
    private(set) var terminalTheme = TerminalTheme.defaultDark
    private var terminalFont = TerminalFontPreferences()
    private var terminalCursor = TerminalCursorPreferences()
    let preferences: AppPreferences
    private var currentSessions: [UUID: UUID] = [:]
    private var secondPanes: [UUID: UUID] = [:]
    private var started = false
    private var mainWindowIsOpen = false
    private var sshDisconnections: [SSHDisconnectionNotice] = []
    @ObservationIgnored private var mutesSSHDisconnections = false
    @ObservationIgnored private var monitorHistories: [HostProfile: MonitorHistory] = [:]
    @ObservationIgnored private var containerWorkspaces: [HostProfile.ID: ContainerWorkspaceModel] = [:]
    @ObservationIgnored private var sshConnections: [String: SSHWorkspaceConnection] = [:]
    @ObservationIgnored private var newSSHProfileToConnect: HostProfile.ID?
    @ObservationIgnored private var afterCredentialUnlock: (() -> Void)?
    @ObservationIgnored private var vaultUnlockTask: Task<Void, Never>?
    @ObservationIgnored private var queuedWorkbenchProfiles: [(profile: HostProfile.ID, workbench: TerminalWorkbenchModel)] = []
    @ObservationIgnored private var scrollbackMemoryMonitor: TerminalScrollbackMemoryMonitor?

    init(preferences: AppPreferences) {
        self.preferences = preferences
        ssh = OpenSSH(credentials: store.credentials)
    }

    var host: HostProfile {
        store.profiles.first(where: { $0.id == selectedHostID })?.resolvingJumpProfiles(in: store.profiles) ?? .local
    }

    var appAccentColor: AppAccentColor { preferences.accentColor }

    func start() {
        mainWindowIsOpen = true
        guard !started else { return }
        started = true
        showsConnectionLoadIssue = store.loadIssue != nil
    }

    func showHost(_ id: HostProfile.ID, section: WorkspaceSection = .overview) {
        guard let host = id == HostProfile.local.id ? .local : store.profiles.first(where: { $0.id == id }) else {
            return
        }
        guard sections(for: host).contains(section) else { return }
        selectedHostID = id
        self.section = section
        if section == .terminal, primary(for: host) == nil, detachedSessions(for: host).isEmpty {
            let selected = self.host
            if selected.kind == .local || (selected.kind == .ssh && sshConnection(for: selected).isConnected) {
                openTerminal(for: selected)
            }
        }
    }

    func sections(for profile: HostProfile) -> [WorkspaceSection] {
        let sections = WorkspaceSection.available(for: profile.kind)
        guard profile.kind == .ssh else { return sections }
        let host = profile.resolvingJumpProfiles(in: store.profiles)
        let connection = sshConnection(for: host)
        guard let capabilities = connection.capabilities else {
            return [.overview, .terminal, .files, .ports]
        }
        return sections.filter {
            capabilities.supports($0) || ($0 == .ports && connection.pendingSections.contains(.ports))
        }
    }

    func showUtility(_ section: WorkspaceSection) {
        guard WorkspaceSection.utilities.contains(section) else { return }
        self.section = section
    }

    func addConnection() {
        editor = ConnectionDraft(profile: HostProfile(), isNew: true)
    }

    func edit(_ host: HostProfile) {
        guard host.kind != .local else { return }
        editor = ConnectionDraft(profile: host, isNew: false)
    }

    func save(_ host: HostProfile, password: String?, sudoPassword: String?) throws {
        let host = try store.save(host, password: password, sudoPassword: sudoPassword)
        reconcileSSHConnections()
        showHost(host.id)
        if editor?.isNew == true, host.kind == .ssh {
            newSSHProfileToConnect = host.id
        }
        editor = nil
    }

    func finishConnectionEditor() {
        guard let id = newSSHProfileToConnect else { return }
        newSSHProfileToConnect = nil
        let selected = host
        guard selected.id == id, selected.kind == .ssh else { return }
        connectSSH(for: selected)
    }

    func remove(_ host: HostProfile) {
        do {
            try store.remove(host)
            preferences.forgetFilePath(for: host.id)
            ContainerWorkspaceModel.removeSettings(for: host.id)
            containerWorkspaces[host.id] = nil
            for session in terminals(for: host) { close(session) }
            monitorHistories = monitorHistories.filter { $0.key.id != host.id }
            reconcileSSHConnections()
            try sshHostTrust.removeProfile(host.id)
            UserDefaults.standard.removeObject(forKey: SSHWorkspaceConnection.detailsPreference(for: host.id))
            if selectedHostID == host.id {
                showHost(HostProfile.local.id)
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    func terminals(for host: HostProfile) -> [TerminalSession] {
        sessions.filter { $0.host.id == host.id }
    }

    var attachedSessions: [TerminalSession] {
        sessions.filter { !isDetached($0.id) }
    }

    func detachedSessions(for host: HostProfile) -> [TerminalSession] {
        terminals(for: host).filter { isDetached($0.id) }
    }

    func focusDetachedTerminal(_ session: TerminalSession) {
        if let terminal = detachedTerminals[session.id] {
            terminal.show()
        } else {
            detachedWorkbench(containing: session.id)?.show()
        }
    }

    private func detachedWorkbench(containing id: UUID) -> DetachedWorkbenchWindow? {
        detachedWorkbenches.first { $0.model.layout?.terminals.contains(id) == true }
    }

    private func detachedWorkbench(for model: TerminalWorkbenchModel) -> DetachedWorkbenchWindow? {
        detachedWorkbenches.first { $0.model === model }
    }

    private func isDetached(_ id: UUID) -> Bool {
        detachedTerminals[id] != nil || detachedWorkbench(containing: id) != nil
    }

    func primary(for host: HostProfile) -> TerminalSession? {
        sessions.first { $0.id == currentSessions[host.id] }
    }

    func secondary(for host: HostProfile) -> TerminalSession? {
        sessions.first { $0.id == secondPanes[host.id] }
    }

    func applyTerminalTheme(_ theme: TerminalTheme) {
        guard terminalTheme != theme else { return }
        terminalTheme = theme
        for session in sessions { session.view?.applyTheme(theme) }
    }

    func applyTerminalFont(_ font: TerminalFontPreferences) {
        guard terminalFont != font else { return }
        terminalFont = font
        for session in sessions { session.view?.applyFont(font) }
    }

    func applyTerminalCursor(_ cursor: TerminalCursorPreferences) {
        guard terminalCursor != cursor else { return }
        terminalCursor = cursor
        for session in sessions { session.view?.applyCursor(cursor) }
    }

    func applyTerminalRenderingMode(_ mode: RenderingMode) {
        for session in sessions { session.view?.renderingMode = mode }
    }

    func applyTerminalBackspaceBehavior(sendsControlH: Bool) {
        for session in sessions { session.view?.backspaceSendsControlH = sendsControlH }
    }

    func updateTerminalScrollback() {
        if preferences.terminalScrollback.usesAvailableMemory, !sessions.isEmpty {
            if scrollbackMemoryMonitor == nil {
                scrollbackMemoryMonitor = TerminalScrollbackMemoryMonitor { [weak self] force in
                    self?.applyTerminalScrollback(force: force)
                }
            }
        } else {
            scrollbackMemoryMonitor = nil
        }
        applyTerminalScrollback(force: true)
    }

    private func applyTerminalScrollback(force: Bool) {
        guard !sessions.isEmpty else { return }
        if let monitor = scrollbackMemoryMonitor {
            let retained = sessions.reduce(UInt64(0)) { $0 + ($1.view?.retainedHistoryBytes ?? 0) }
            let budget = TerminalScrollbackBudget.bytes(physical: ProcessInfo.processInfo.physicalMemory,
                                                        available: MacMetricsCollector.availableMemoryBytes(),
                                                        retainedHistory: retained, pressure: monitor.pressure)
            let perSession = budget / UInt64(sessions.count)
            for session in sessions { session.view?.limitScrollback(toBytes: perSession, force: force) }
        } else {
            let limit = preferences.terminalScrollback.lines
            for session in sessions { session.view?.limitScrollback(toLines: limit) }
        }
    }

    func openCurrentTerminal() {
        if let window = detachedWorkbenches.first(where: \.isKey) {
            openWorkbenchTerminal(for: .local, in: window.model)
            return
        }
        if section == .terminalWorkbench {
            openWorkbenchTerminal(for: .local, in: terminalWorkbench)
            return
        }
        section = .terminal
        openTerminal(for: host)
    }

    func showTerminalWorkbench(adding session: TerminalSession? = nil) {
        if let session, !isDetached(session.id) { terminalWorkbench.add(session.id) }
        section = .terminalWorkbench
    }

    var availableWorkbenchSessions: [TerminalSession] {
        let placed = Set(terminalWorkbench.layout?.terminals ?? [])
        return attachedSessions.filter { !placed.contains($0.id) }
    }

    func openWorkbenchTerminal(for profile: HostProfile, in workbench: TerminalWorkbenchModel) {
        let window = detachedWorkbench(for: workbench)
        guard window != nil || (workbench === terminalWorkbench && mainWindowIsOpen) else { return }
        let host = profile.resolvingJumpProfiles(in: store.profiles)
        if let window, needsTerminalAuthorization(for: host) {
            window.showMainWindow()
        }
        authorizeConnection(for: host) { [weak self, weak workbench] in
            guard let self, let workbench else { return }
            let window = detachedWorkbench(for: workbench)
            guard window != nil || (workbench === terminalWorkbench && mainWindowIsOpen) else { return }
            let session = startTerminal(for: host, asPrimary: window == nil)
            guard !isDetached(session.id) else { return }
            // A serial device may already have a running session in the main workbench.
            if window != nil, terminalWorkbench.layout?.terminals.contains(session.id) == true { return }
            workbench.add(session.id)
            if window != nil { removeFromHostPanes(session) }
        }
    }

    func addWorkbenchTerminals(_ choices: [WorkbenchTerminalChoice], to workbench: TerminalWorkbenchModel) {
        let window = detachedWorkbench(for: workbench)
        guard window != nil || (workbench === terminalWorkbench && mainWindowIsOpen) else { return }
        let availableSessions = Dictionary(uniqueKeysWithValues: availableWorkbenchSessions.map { ($0.id, $0) })
        for choice in choices {
            switch choice {
            case .session(let id):
                guard let session = availableSessions[id] else { continue }
                workbench.add(id)
                if window != nil { removeFromHostPanes(session) }
            case .newTerminal(let profileID):
                queuedWorkbenchProfiles.append((profileID, workbench))
            }
        }
        openQueuedWorkbenchTerminals()
    }

    func openQueuedWorkbenchTerminals() {
        // Each SSH attempt and vault unlock has its own sheet. Start the next after dismissal.
        while sshDiagnostics == nil, !showsCredentialUnlock, vaultUnlockTask == nil,
              problem == nil, !queuedWorkbenchProfiles.isEmpty {
            let (id, workbench) = queuedWorkbenchProfiles.removeFirst()
            if let profile = id == HostProfile.local.id ? .local : store.profiles.first(where: { $0.id == id }) {
                openWorkbenchTerminal(for: profile, in: workbench)
            }
        }
    }

    func reconnectTerminal(_ session: TerminalSession, showAuthorization: (() -> Void)? = nil) {
        let profile = store.profiles.first { $0.id == session.host.id } ?? session.host
        let host = profile.resolvingJumpProfiles(in: store.profiles)
        if needsTerminalAuthorization(for: host) { showAuthorization?() }
        reconnect(session, to: host)
    }

    private func needsTerminalAuthorization(for host: HostProfile) -> Bool {
        (host.kind == .ssh && !sshConnection(for: host).isConnected)
            || (host.kind == .telnet && store.vaultTouchIDEnabled && !store.vaultUnlocked)
    }

    func workbenchTargets(in workbench: TerminalWorkbenchModel) -> [TerminalSession] {
        let selected = workbench.selection
        return sessions.filter { selected.contains($0.id) && $0.state == .running }
    }

    private func configureWorkbenchInput(_ session: TerminalSession) {
        let source = session.id
        session.view?.broadcastInput = { [weak self, weak session] input in
            guard let self, let session else { return }
            let workbench = detachedWorkbench(containing: source)?.model
                ?? (section == .terminalWorkbench ? terminalWorkbench : nil)
            guard let workbench, workbench.broadcastsInput, workbench.selection.contains(source),
                  session.state == .running else { return }
            for target in workbenchTargets(in: workbench) where target.id != source {
                target.view?.receiveUserInput(input)
            }
        }
    }

    func toggleCurrentSplit() {
        guard host.kind != .serial, !detachedWorkbenches.contains(where: \.isKey) else { return }
        section = .terminal
        toggleSplit(for: host)
    }

    func openTerminal(for host: HostProfile) {
        authorizeConnection(for: host) { [weak self] in
            _ = self?.startTerminal(for: host)
        }
    }

    func openRemoteProgram(for host: HostProfile, title: String, command: String) {
        authorizeConnection(for: host) { [weak self] in
            guard let self else { return }
            let program = TerminalSession.RemoteProgram(title: title, command: command)
            _ = startTerminal(for: host, remoteProgram: program)
            showHost(host.id, section: .terminal)
        }
    }

    private func startTerminal(for host: HostProfile, asPrimary: Bool = true,
                               remoteProgram: TerminalSession.RemoteProgram? = nil) -> TerminalSession {
        if host.kind == .serial, let existing = terminals(for: host).first(where: { $0.state == .running }) {
            if isDetached(existing.id) {
                focusDetachedTerminal(existing)
            } else if asPrimary {
                select(existing)
            }
            return existing
        }
        let session = TerminalSession(host: host, ssh: ssh, theme: terminalTheme, font: terminalFont,
                                      cursor: terminalCursor, encoding: preferences.terminalEncoding,
                                      terminalType: preferences.terminalType,
                                      backspaceSendsControlH: preferences.terminalBackspaceSendsControlH,
                                      renderingMode: preferences.terminalRenderingMode,
                                      remoteProgram: remoteProgram) { [weak self] in
            guard let self else { return }
            preferences.updateTerminalActivity(sessions.contains { $0.state.isActive })
        }
        sessions.append(session)
        configureWorkbenchInput(session)
        if asPrimary { currentSessions[host.id] = session.id }
        updateTerminalScrollback()
        session.start()
        return session
    }

    func select(_ session: TerminalSession) {
        guard !isDetached(session.id) else { return }
        let host = session.host
        if secondPanes[host.id] == session.id {
            secondPanes[host.id] = currentSessions[host.id]
        }
        currentSessions[host.id] = session.id
    }

    func close(_ session: TerminalSession) {
        terminalWorkbench.remove(session.id)
        detachedWorkbench(containing: session.id)?.model.remove(session.id)
        let window = detachedTerminals.removeValue(forKey: session.id)
        window?.dismiss()
        session.stop()
        sessions.removeAll { $0.id == session.id }
        updateTerminalScrollback()
        removeFromHostPanes(session)
        if window != nil { closeTerminalsIfLastWindowClosed() }
    }

    func detachWorkbench(showMainWindow: @escaping () -> Void) {
        let model = terminalWorkbench
        guard let layout = model.layout else { return }
        let window = DetachedWorkbenchWindow(model: model, workspace: self, showMainWindow: showMainWindow)
        detachedWorkbenches.append(window)
        terminalWorkbench = TerminalWorkbenchModel()
        let placed = Set(layout.terminals)
        for session in sessions where placed.contains(session.id) { removeFromHostPanes(session) }
        window.show()
    }

    func closeWorkbench(_ window: DetachedWorkbenchWindow) {
        guard let index = detachedWorkbenches.firstIndex(where: { $0 === window }) else { return }
        detachedWorkbenches.remove(at: index)
        queuedWorkbenchProfiles.removeAll { $0.workbench === window.model }
        let placed = Set(window.model.layout?.terminals ?? [])
        for session in sessions where placed.contains(session.id) { close(session) }
        closeTerminalsIfLastWindowClosed()
    }

    func removeWorkbenchTerminal(_ session: TerminalSession, from model: TerminalWorkbenchModel, opensHostView: Bool = false) {
        if let window = detachedWorkbench(for: model) {
            model.remove(session.id)
            if primary(for: session.host) == nil { select(session) }
            if opensHostView || !mainWindowIsOpen { window.showMainWindow() }
        } else if !opensHostView {
            model.remove(session.id)
        }
        if opensHostView {
            select(session)
            showHost(session.host.id, section: .terminal)
        }
    }

    func detach(_ session: TerminalSession, from origin: DetachedTerminalWindow.Origin, showMainWindow: @escaping () -> Void) {
        guard sessions.contains(where: { $0.id == session.id }) else { return }
        if let existing = detachedTerminals[session.id] {
            existing.show()
            return
        }
        let workbench = detachedWorkbench(containing: session.id)?.model ?? terminalWorkbench
        let workbenchTarget = workbench.layout?.terminals.contains(session.id) == true
            ? workbench.selection.contains(session.id) : nil
        let window = DetachedTerminalWindow(session: session, workspace: self, origin: origin,
                                            workbenchTarget: workbenchTarget, showMainWindow: showMainWindow)
        detachedTerminals[session.id] = window
        workbench.remove(session.id)
        removeFromHostPanes(session)
        window.show()
    }

    func reattach(_ session: TerminalSession, from window: DetachedTerminalWindow, showMainWindow: @escaping () -> Void) {
        guard detachedTerminals[session.id] === window else { return }
        detachedTerminals.removeValue(forKey: session.id)
        let destination: DetachedWorkbenchWindow? = if case .workbench(let model) = window.origin {
            detachedWorkbench(for: model)
        } else {
            nil
        }
        if let wasSelected = window.workbenchTarget {
            let model = destination?.model ?? terminalWorkbench
            model.add(session.id)
            if !wasSelected { model.setSelected(session.id, false) }
        }
        if let destination {
            DispatchQueue.main.async { destination.show() }
            return
        }
        switch window.origin {
        case .host:
            select(session)
            showHost(session.host.id, section: .terminal)
        case .workbench:
            if primary(for: session.host) == nil { select(session) }
            showTerminalWorkbench()
        }
        DispatchQueue.main.async { showMainWindow() }
    }

    private func removeFromHostPanes(_ session: TerminalSession) {
        let host = session.host
        if secondPanes[host.id] == session.id { secondPanes[host.id] = nil }
        if currentSessions[host.id] == session.id {
            if let secondary = secondPanes.removeValue(forKey: host.id) {
                currentSessions[host.id] = secondary
            } else {
                currentSessions[host.id] = attachedSessions.last(where: { $0.host.id == host.id })?.id
            }
        }
    }

    func reconnect(_ session: TerminalSession, to host: HostProfile) {
        authorizeConnection(for: host) { [weak self, weak session] in
            guard let self, let session, sessions.contains(where: { $0.id == session.id }) else { return }
            session.reconnect(to: host, theme: terminalTheme, font: terminalFont, cursor: terminalCursor,
                              encoding: preferences.terminalEncoding, terminalType: preferences.terminalType,
                              backspaceSendsControlH: preferences.terminalBackspaceSendsControlH,
                              renderingMode: preferences.terminalRenderingMode)
            configureWorkbenchInput(session)
            updateTerminalScrollback()
        }
    }

    func toggleSplit(for host: HostProfile) {
        guard host.kind != .serial else { return }
        if secondPanes.removeValue(forKey: host.id) != nil { return }
        if let first = primary(for: host) {
            openSplitCompanion(for: host, first: first)
        } else {
            authorizeConnection(for: host) { [weak self] in
                guard let self else { return }
                let first = startTerminal(for: host)
                openSplitCompanion(for: host, first: first)
            }
        }
    }

    private func openSplitCompanion(for host: HostProfile, first: TerminalSession) {
        if let companion = attachedSessions.last(where: { $0.host.id == host.id && $0.id != first.id && $0.state.isOpen }) {
            secondPanes[host.id] = companion.id
            return
        }
        authorizeConnection(for: host) { [weak self, weak first] in
            guard let self, let first, primary(for: host)?.id == first.id else { return }
            secondPanes[host.id] = startTerminal(for: host, asPrimary: false).id
        }
    }

    func clearSavedSSHPasswords() async throws {
        try await store.clearPasswords()
        reconcileSSHConnections()
    }

    func resetCredentialVault() async throws {
        try await store.clearPasswords(in: .encryptedVault)
        reconcileSSHConnections()
    }

    func requestCredentialUnlock(then action: (() -> Void)? = nil) {
        guard !showsCredentialUnlock, vaultUnlockTask == nil else { return }
        if store.vaultUnlocked {
            action?()
            return
        }
        guard !store.isCredentialStorageBusy else {
            problem = CredentialVaultError.busy.localizedDescription
            return
        }
        afterCredentialUnlock = action
        credentialUnlockNotice = nil
        guard store.vaultTouchIDEnabled else {
            showsCredentialUnlock = true
            return
        }
        vaultUnlockTask = Task { [weak self] in
            guard let self else { return }
            defer {
                vaultUnlockTask = nil
                openQueuedWorkbenchTerminals()
            }
            do {
                try await store.unlockCredentialVaultWithTouchID()
                finishCredentialUnlock()
            } catch is CancellationError {
                afterCredentialUnlock = nil
            } catch {
                credentialUnlockNotice = error.localizedDescription
                showsCredentialUnlock = true
            }
        }
    }

    func finishCredentialUnlock() {
        let action = afterCredentialUnlock
        afterCredentialUnlock = nil
        credentialUnlockNotice = nil
        if store.vaultUnlocked { action?() }
        openQueuedWorkbenchTerminals()
    }

    private func authorizeConnection(for host: HostProfile, then action: @escaping () -> Void) {
        if host.kind == .ssh {
            let connection = sshConnection(for: host)
            guard !connection.isDisconnecting else { return }
            if connection.isConnected {
                action()
            } else {
                connectSSH(for: host, onConnected: action)
            }
            return
        }
        if host.kind != .telnet {
            action()
            return
        }
        guard store.vaultTouchIDEnabled, !store.vaultUnlocked else {
            action()
            return
        }
        requestCredentialUnlock { [weak self] in
            guard self?.store.profiles.contains(host) == true else { return }
            action()
        }
    }

    func checkSSHCredentialStorage() throws {
        guard !store.isCredentialStorageBusy else { throw CredentialVaultError.busy }
        try store.credentials.requireTouchIDVaultUnlocked()
    }

    func connectSSH(for host: HostProfile, onConnected: (() -> Void)? = nil) {
        let connection = sshConnection(for: host)
        guard connection.status != .running, !connection.isDisconnecting else { return }
        if store.storageMode == .encryptedVault, !store.vaultUnlocked,
           store.vaultTouchIDEnabled || host.sshPasswordID != nil || host.jumpProfiles.values.contains(where: { $0.sshPasswordID != nil }) {
            requestCredentialUnlock { [weak self] in
                guard let self, store.profiles.first(where: { $0.id == host.id })?
                    .resolvingJumpProfiles(in: store.profiles) == host else { return }
                connectSSH(for: host, onConnected: onConnected)
            }
            return
        }
        sshDiagnostics = SSHDiagnosticsPresentation(connection: connection, dismissOnSuccess: true)
        connection.connect(using: self, onConnected: onConnected)
    }

    func canDisconnect(_ profile: HostProfile) -> Bool {
        switch profile.kind {
        case .local:
            return false
        case .ssh:
            let connection = sshConnection(for: profile.resolvingJumpProfiles(in: store.profiles))
            return !connection.isDisconnecting && (connection.isConnected || terminals(for: profile).contains {
                $0.usesMosh && $0.state.isOpen
            })
        case .serial, .telnet:
            return terminals(for: profile).contains { $0.state.isOpen }
        }
    }

    func disconnect(_ profile: HostProfile) {
        switch profile.kind {
        case .local:
            break
        case .ssh:
            let host = profile.resolvingJumpProfiles(in: store.profiles)
            let connection = sshConnection(for: host)
            if connection.isConnected {
                connection.disconnect(using: self)
            } else {
                for session in terminals(for: host) where session.usesMosh { close(session) }
            }
        case .serial, .telnet:
            for session in terminals(for: profile) where session.state.isOpen { close(session) }
        }
    }

    func showSSHDiagnostics(for host: HostProfile) {
        sshDiagnostics = SSHDiagnosticsPresentation(connection: sshConnection(for: host), dismissOnSuccess: false)
    }

    func sshConnection(for host: HostProfile) -> SSHWorkspaceConnection {
        let identity = OpenSSH.profileIdentity(host)
        if let connection = sshConnections[identity] { return connection }
        let connection = SSHWorkspaceConnection(host: host, preferences: preferences)
        sshConnections[identity] = connection
        return connection
    }

    var sshDisconnection: SSHDisconnectionNotice? { sshDisconnections.first }

    func acknowledgeSSHDisconnection(_ id: UUID, mute: Bool) {
        guard sshDisconnection?.id == id else { return }
        if mute {
            mutesSSHDisconnections = true
            sshDisconnections.removeAll()
        } else {
            sshDisconnections.removeFirst()
        }
    }

    func sshConnectionDidDrop(_ connection: SSHWorkspaceConnection, reconnecting: Bool) {
        resetSSHWorkspace(for: connection.host, keepMosh: true, keepDetached: true)
        if !reconnecting, sshDiagnostics?.connection === connection,
           sshDiagnostics?.dismissOnSuccess == true {
            sshDiagnostics = nil
        }
        if !mutesSSHDisconnections {
            sshDisconnections.append(SSHDisconnectionNotice(hostName: connection.host.name))
        }
    }

    func sshConnectionDidDisconnect(_ connection: SSHWorkspaceConnection) {
        resetSSHWorkspace(for: connection.host)
        if sshDiagnostics?.connection === connection { sshDiagnostics = nil }
    }

    private func resetSSHWorkspace(for host: HostProfile, keepMosh: Bool = false, keepDetached: Bool = false) {
        for session in terminals(for: host) where session.host.kind == .ssh && !(keepMosh && session.usesMosh) {
            if keepDetached && isDetached(session.id) {
                session.stop()
            } else {
                close(session)
            }
        }
        monitorHistories = monitorHistories.filter { $0.key.id != host.id }
        fileTasks.connectionDidClose(for: host)
    }

    private func reconcileSSHConnections() {
        for (identity, connection) in sshConnections {
            if let profile = store.profiles.first(where: { $0.id == connection.host.id })?
                .resolvingJumpProfiles(in: store.profiles), OpenSSH.profileIdentity(profile) == identity {
                connection.updateProfile(profile)
            } else {
                connection.cancel()
                connection.resetConnection()
                ssh.disconnect(connection.host)
                resetSSHWorkspace(for: connection.host)
                sshConnections.removeValue(forKey: identity)
            }
        }
    }

    private func closeSSHConnections() {
        for connection in sshConnections.values {
            connection.cancel()
            connection.resetConnection()
        }
        ssh.disconnectAll()
    }

    func history(for host: HostProfile) -> MonitorHistory {
        if let history = monitorHistories[host] { return history }
        let history = MonitorHistory()
        monitorHistories[host] = history
        return history
    }

    func containerWorkspace(for host: HostProfile, capabilities: SSHHostCapabilities) -> ContainerWorkspaceModel {
        if let model = containerWorkspaces[host.id], model.host == host, model.platform == capabilities.platform { return model }
        let model = ContainerWorkspaceModel(host: host, ssh: ssh, platform: capabilities.platform,
                                            reachableEngines: capabilities.reachableContainerEngines)
        containerWorkspaces[host.id] = model
        return model
    }

    func closeMainWindow() {
        mainWindowIsOpen = false
        queuedWorkbenchProfiles.removeAll { $0.workbench === terminalWorkbench }
        if closeTerminalsIfLastWindowClosed() { return }
        for session in attachedSessions { close(session) }
        terminalWorkbench.reset()
        let retained = Set(sessions.filter { $0.host.kind == .ssh }.map { OpenSSH.profileIdentity($0.host) })
        for (identity, connection) in sshConnections where !retained.contains(identity) {
            connection.cancel()
            connection.resetConnection()
            ssh.disconnect(connection.host)
            fileTasks.connectionDidClose(for: connection.host)
        }
    }

    @discardableResult
    private func closeTerminalsIfLastWindowClosed() -> Bool {
        guard !mainWindowIsOpen, detachedTerminals.isEmpty, detachedWorkbenches.isEmpty else { return false }
        closeAllTerminals()
        return true
    }

    private func closeAllTerminals() {
        queuedWorkbenchProfiles.removeAll()
        vaultUnlockTask?.cancel()
        afterCredentialUnlock = nil
        sshDisconnections.removeAll()
        closeSSHConnections()
        for window in detachedTerminals.values { window.dismiss() }
        detachedTerminals.removeAll()
        let workbenches = detachedWorkbenches
        detachedWorkbenches.removeAll()
        for window in workbenches { window.dismiss() }
        for session in sessions { session.stop() }
        sessions.removeAll()
        terminalWorkbench.reset()
        updateTerminalScrollback()
        currentSessions.removeAll()
        secondPanes.removeAll()
    }

    func shutdown() {
        fileTasks.saveProgressBeforeQuit()
        closeAllTerminals()
        ssh.shutdown()
    }
}
