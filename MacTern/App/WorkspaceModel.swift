import Foundation
import Observation

enum WorkspaceSection: Hashable, Identifiable {
    case overview, terminal, files, monitor, ports, processes, portScanner, ipv4SubnetCalculator, fileChecksum
    case system(SystemTool)

    var id: Self { self }

    var title: String {
        switch self {
        case .overview: String(localized: "Overview")
        case .terminal: String(localized: "Terminal")
        case .files: String(localized: "Files")
        case .monitor: String(localized: "Monitor")
        case .ports: String(localized: "Ports")
        case .processes: String(localized: "Processes")
        case .portScanner: String(localized: "Port Scan")
        case .ipv4SubnetCalculator: String(localized: "IPv4 Subnet Calculator")
        case .fileChecksum: String(localized: "File Checksum")
        case .system(let tool): tool.title
        }
    }

    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .terminal: "terminal"
        case .files: "folder"
        case .monitor: "chart.xyaxis.line"
        case .ports: "network"
        case .processes: "list.bullet.rectangle"
        case .portScanner: "dot.scope"
        case .ipv4SubnetCalculator: "point.3.connected.trianglepath.dotted"
        case .fileChecksum: "doc.text.magnifyingglass"
        case .system(let tool): tool.icon
        }
    }

    static let utilities: [Self] = [.portScanner, .ipv4SubnetCalculator, .fileChecksum]

    static func available(for kind: HostKind) -> [Self] {
        switch kind {
        case .local: [.overview, .terminal, .monitor, .ports, .processes]
        case .ssh: [.overview, .terminal, .files, .monitor] + SystemTool.allCases.map(Self.system)
        case .serial, .telnet: [.overview, .terminal]
        }
    }
}

struct ConnectionDraft: Identifiable {
    var profile: HostProfile
    let isNew: Bool

    var id: UUID { profile.id }
}

@MainActor @Observable
final class WorkspaceModel {
    let store = HostStore()
    let ssh = OpenSSH()
    let localTraffic = MacTrafficHistory()
    let localMonitor = MonitorHistory()
    let localProcesses = LocalProcessModel()

    private var selectedHostID = HostProfile.local.id
    private(set) var section = WorkspaceSection.overview
    var editor: ConnectionDraft?
    var problem: String?
    private(set) var sessions: [TerminalSession] = []
    private(set) var terminalTheme = TerminalTheme.defaultDark
    private var terminalFont = TerminalFontPreferences()
    private var currentSessions: [UUID: UUID] = [:]
    private var secondPanes: [UUID: UUID] = [:]
    private var started = false
    @ObservationIgnored private var monitorHistories: [HostProfile: MonitorHistory] = [:]
    private var knownSSHProfiles: [HostProfile] = []

    var host: HostProfile {
        store.profiles.first(where: { $0.id == selectedHostID })?.resolvingJumpProfiles(in: store.profiles) ?? .local
    }

    func start() {
        guard !started else { return }
        started = true
        problem = store.loadIssue
    }

    func showHost(_ id: HostProfile.ID, section: WorkspaceSection = .overview) {
        guard let host = id == HostProfile.local.id ? .local : store.profiles.first(where: { $0.id == id }) else {
            return
        }
        guard WorkspaceSection.available(for: host.kind).contains(section) else { return }
        selectedHostID = id
        self.section = section
        if section == .terminal, host.kind == .local, primary(for: host) == nil {
            openTerminal(for: host)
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

    func save(_ host: HostProfile, password: String?) throws {
        let host = try store.save(host, password: password)
        rememberSSHConfiguration(host.resolvingJumpProfiles(in: store.profiles))
        showHost(host.id)
        editor = nil
    }

    func remove(_ host: HostProfile) {
        do {
            try store.remove(host)
            for session in terminals(for: host) { close(session) }
            monitorHistories = monitorHistories.filter { $0.key.id != host.id }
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

    func primary(for host: HostProfile) -> TerminalSession? {
        sessions.first { $0.id == currentSessions[host.id] }
    }

    func secondary(for host: HostProfile) -> TerminalSession? {
        sessions.first { $0.id == secondPanes[host.id] }
    }

    func applyTerminalTheme(_ theme: TerminalTheme) {
        guard terminalTheme != theme else { return }
        terminalTheme = theme
        for session in sessions { theme.apply(to: session.view) }
    }

    func applyTerminalFont(_ font: TerminalFontPreferences) {
        guard terminalFont != font else { return }
        terminalFont = font
        for session in sessions { font.apply(to: session.view) }
    }

    func openCurrentTerminal() {
        section = .terminal
        openTerminal(for: host)
    }

    func toggleCurrentSplit() {
        guard host.kind != .serial else { return }
        section = .terminal
        toggleSplit(for: host)
    }

    @discardableResult
    func openTerminal(for host: HostProfile, asPrimary: Bool = true) -> TerminalSession {
        if host.kind == .serial, let existing = terminals(for: host).first(where: { $0.state == .running }) {
            select(existing)
            return existing
        }
        rememberSSHConfiguration(host)
        let session = TerminalSession(host: host, ssh: ssh, theme: terminalTheme, font: terminalFont)
        sessions.append(session)
        if asPrimary { currentSessions[host.id] = session.id }
        session.start()
        return session
    }

    func select(_ session: TerminalSession) {
        let host = session.host
        if secondPanes[host.id] == session.id {
            secondPanes[host.id] = currentSessions[host.id]
        }
        currentSessions[host.id] = session.id
    }

    func close(_ session: TerminalSession) {
        let host = session.host
        session.stop()
        sessions.removeAll { $0.id == session.id }
        if secondPanes[host.id] == session.id { secondPanes[host.id] = nil }
        if currentSessions[host.id] == session.id {
            if let secondary = secondPanes.removeValue(forKey: host.id) {
                currentSessions[host.id] = secondary
            } else {
                currentSessions[host.id] = terminals(for: host).last?.id
            }
        }
    }

    func reconnect(_ session: TerminalSession, to host: HostProfile) {
        rememberSSHConfiguration(host)
        session.reconnect(to: host, theme: terminalTheme, font: terminalFont)
    }

    func toggleSplit(for host: HostProfile) {
        guard host.kind != .serial else { return }
        if secondPanes.removeValue(forKey: host.id) != nil { return }
        let first = primary(for: host) ?? openTerminal(for: host)
        let companion = terminals(for: host).last { $0.id != first.id && $0.state.isOpen }
            ?? openTerminal(for: host, asPrimary: false)
        secondPanes[host.id] = companion.id
    }

    func history(for host: HostProfile) -> MonitorHistory {
        if let history = monitorHistories[host] { return history }
        let history = MonitorHistory()
        monitorHistories[host] = history
        return history
    }

    func closeAllTerminals() {
        for session in sessions { session.stop() }
        sessions.removeAll()
        currentSessions.removeAll()
        secondPanes.removeAll()
    }

    func shutdown() {
        closeAllTerminals()
        ssh.shutdown(knownSSHProfiles)
    }

    private func rememberSSHConfiguration(_ host: HostProfile) {
        if host.kind == .ssh, !knownSSHProfiles.contains(host) { knownSSHProfiles.append(host) }
    }
}
