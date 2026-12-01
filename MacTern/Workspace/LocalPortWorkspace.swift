import AppKit
import SwiftUI

struct LocalPortWorkspace: View {
    private enum ScopeFilter: CaseIterable {
        case all, nonLoopback, loopback

        var title: String {
            switch self {
            case .all: String(localized: "All Scopes")
            case .nonLoopback: String(localized: "Non-Loopback")
            case .loopback: String(localized: "Loopback Only")
            }
        }

        func matches(_ scope: LocalPort.Scope) -> Bool {
            switch self {
            case .all: true
            case .nonLoopback: scope != .loopback
            case .loopback: scope == .loopback
            }
        }
    }

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var snapshot: LocalPortSnapshot?
    @State private var applicationIcons: [pid_t: NSImage] = [:]
    @State private var lastUpdated: Date?
    @State private var issue: String?
    @State private var isRefreshing = true
    @State private var refreshRequest = UUID()
    @State private var requestedAdministratorRead = false
    @State private var confirmsAdministratorRead = false
    @State private var query = ""
    @State private var scopeFilter: ScopeFilter = .all
    @State private var sortOrder = [KeyPathComparator(\LocalPort.port)]

    private static let secondarySortOrder = [
        KeyPathComparator(\LocalPort.port),
        KeyPathComparator(\LocalPort.protocolLabel),
        KeyPathComparator(\LocalPort.address),
        KeyPathComparator(\LocalPort.ownerLabel)
    ]

    private var ports: [LocalPort] { snapshot?.ports ?? [] }
    private var readAsAdministrator: Bool { snapshot?.source == .administrator }

    private var displayedPorts: [LocalPort] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ports.filter { port in
            guard scopeFilter == .all || scopeFilter.matches(port.scope) else { return false }
            guard !search.isEmpty else { return true }
            return [String(port.port), port.protocolLabel, port.address, port.process ?? "", port.pid.map(String.init) ?? ""]
                .contains { $0.localizedStandardContains(search) }
        }.sorted(using: sortOrder + Self.secondarySortOrder)
    }

    var body: some View {
        let displayed = displayedPorts
        VStack(spacing: 0) {
            controls
            if let issue, lastUpdated != nil, !isRefreshing {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            if lastUpdated != nil {
                table(displayed)
                    .overlay {
                        if displayed.isEmpty {
                            if ports.isEmpty, snapshot?.isSystemWide == false {
                                ContentUnavailableView("No Visible Ports", systemImage: "network")
                            } else if ports.isEmpty {
                                ContentUnavailableView("No Listening or Bound Ports", systemImage: "network")
                            } else {
                                ContentUnavailableView("No Matching Ports", systemImage: "magnifyingglass")
                            }
                        }
                    }
            } else if let issue, !isRefreshing {
                ContentUnavailableView {
                    Label("Couldn’t Read Local Ports", systemImage: "exclamationmark.circle")
                } description: {
                    Text(issue).textSelection(.enabled)
                }
            } else {
                ProgressView("Reading local ports…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            status(count: displayed.count)
        }
        .alert("Read Ports as Administrator", isPresented: $confirmsAdministratorRead) {
            Button("Cancel", role: .cancel) {}
            Button("Continue to Authorization") { requestRefresh(asAdministrator: true) }
        } message: {
            Text(LocalAdministratorPorts.authorizationPurpose)
        }
        .task(id: refreshRequest) {
            let asAdministrator = requestedAdministratorRead
            requestedAdministratorRead = false
            await refresh(asAdministrator: asAdministrator)
        }
    }

    private var controls: some View {
        WorkspaceControlGroup {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Search ports or processes", text: $query)
                        .textFieldStyle(.plain)
                        .help("Search by port, protocol, address, process name, or PID.")
                }
                .padding(.horizontal, 10)
                .frame(height: 29)
                .workspaceControlSurface()

                Picker("Binding Scope", selection: $scopeFilter) {
                    ForEach(ScopeFilter.allCases, id: \.self) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("Filter by binding scope")

                Button("Refresh", systemImage: "arrow.clockwise") {
                    requestRefresh(asAdministrator: readAsAdministrator)
                }
                .workspaceButtonStyle()
                .disabled(isRefreshing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func table(_ ports: [LocalPort]) -> some View {
        Table(ports, sortOrder: $sortOrder) {
            TableColumn("Port", value: \.port) { port in
                Text(port.port, format: .number.grouping(.never)).monospacedDigit()
            }
            .width(48)
            TableColumn("Protocol", value: \.protocolLabel)
                .width(min: 83, ideal: 96)
            TableColumn("Local Address", value: \.address) { port in
                Text(port.address)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(port.address)
            }
            .width(min: 86, ideal: 156)
            TableColumn("Binding Scope", value: \.scope.title) { port in
                Text(port.scope.title)
                    .foregroundStyle(port.scope == .loopback ? .secondary : .primary)
            }
            .width(min: 92, ideal: 112)
            TableColumn("Process", value: \.ownerLabel) { port in
                LocalProcessLabel(title: port.ownerLabel, icon: port.pid.flatMap { applicationIcons[$0] })
            }
            .width(min: 94, ideal: 160)
        }
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
    }

    private func status(count: Int) -> some View {
        let portCount = count == 1 ? String(localized: "1 port") : String(localized: "\(count) ports")
        let administratorTitle: LocalizedStringResource = readAsAdministrator
            ? "Read as Administrator" : "Reload as Administrator"
        return HStack(spacing: 8) {
            Button {
                confirmsAdministratorRead = true
            } label: {
                Label(administratorTitle, systemImage: readAsAdministrator ? "checkmark.shield" : "lock.shield")
            }
            .workspaceButtonStyle()
            .controlSize(.small)
            .disabled(isRefreshing || readAsAdministrator)

            Spacer()
            HStack(spacing: 6) {
                if let lastUpdated {
                    if isRefreshing {
                        ProgressView().controlSize(.small)
                        Text("\(portCount) · Refreshing…")
                    } else {
                        let time = lastUpdated.formatted(date: .omitted, time: .standard)
                        Text("\(portCount) · Updated \(time)")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .frame(height: 32)
    }

    private func requestRefresh(asAdministrator: Bool) {
        guard !isRefreshing else { return }
        isRefreshing = true
        requestedAdministratorRead = asAdministrator
        refreshRequest = UUID()
    }

    private func refresh(asAdministrator: Bool) async {
        isRefreshing = true
        defer { if !Task.isCancelled { isRefreshing = false } }
        do {
            let result = try await LocalPortSnapshot.read(asAdministrator: asAdministrator)
            try Task.checkCancellation()
            let ownerPIDs = Set(result.ports.compactMap(\.pid))
            applicationIcons = NSWorkspace.shared.runningApplicationsByPID
                .filter { ownerPIDs.contains($0.key) }
                .compactMapValues(\.icon)
            snapshot = result
            lastUpdated = .now
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}
