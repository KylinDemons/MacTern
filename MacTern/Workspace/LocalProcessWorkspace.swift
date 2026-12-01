import SwiftUI

struct LocalProcessWorkspace: View {
    private enum RefreshInterval: Int, CaseIterable {
        case oneSecond = 1
        case twoSeconds = 2
        case fiveSeconds = 5

        var duration: Duration { .seconds(rawValue) }
    }

    let model: LocalProcessModel

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @AppStorage("localProcessRefreshInterval") private var refreshInterval = RefreshInterval.twoSeconds
    @State private var sortOrder = [KeyPathComparator(\LocalProcess.name, comparator: .localizedStandard)]
    @State private var selection: LocalProcess.ID?
    @State private var pendingForceQuit: LocalProcess?
    @State private var query = ""

    private var displayedProcesses: [LocalProcess] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let processes = search.isEmpty ? model.processes : model.processes.filter {
            $0.name.localizedStandardContains(search) || $0.user.localizedStandardContains(search)
                || String($0.pid).contains(search)
        }
        return processes.sorted(using: sortOrder + [
            KeyPathComparator(\LocalProcess.name, comparator: .localizedStandard), KeyPathComparator(\LocalProcess.pid)
        ])
    }

    var body: some View {
        let processes = displayedProcesses
        VStack(spacing: 0) {
            controls
            if let issue = model.readIssue, model.hasLoaded {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            if model.hasLoaded {
                table(processes)
                    .overlay {
                        if processes.isEmpty {
                            ContentUnavailableView("No Matching Processes", systemImage: "magnifyingglass")
                        }
                    }
            } else if let issue = model.readIssue {
                ContentUnavailableView {
                    Label("Couldn’t Read Local Processes", systemImage: "exclamationmark.circle")
                } description: {
                    Text(issue).textSelection(.enabled)
                }
            } else {
                ProgressView("Reading local processes…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            status(count: processes.count)
        }
        .task(id: refreshInterval) { await model.poll(every: refreshInterval.duration) }
        .alert("Couldn’t Complete Process Operation", isPresented: Binding(
            get: { model.operationIssue != nil },
            set: { if !$0 { model.operationIssue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.operationIssue ?? "")
        }
        .alert("Force Quit Process?", isPresented: Binding(
            get: { pendingForceQuit != nil },
            set: { if !$0 { pendingForceQuit = nil } }
        ), presenting: pendingForceQuit) { process in
            Button("Cancel", role: .cancel) {}
            Button("Force Quit", role: .destructive) {
                Task { await model.terminate(process, signal: .forceQuit) }
            }
        } message: { process in
            Text("Force quitting \(process.name) (PID \(process.pid)) may lose unsaved work.")
        }
    }

    private var controls: some View {
        WorkspaceControlGroup {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Search processes", text: $query)
                        .textFieldStyle(.plain)
                        .help("Search by process name, PID, or user.")
                }
                .padding(.horizontal, 10)
                .frame(height: 29)
                .workspaceControlSurface()

                Picker("Auto Refresh Interval", selection: $refreshInterval) {
                    ForEach(RefreshInterval.allCases, id: \.self) { interval in
                        Text(interval.duration, format: .units(allowed: [.seconds], width: .wide))
                            .tag(interval)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .help("Auto Refresh Interval")

                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await model.refresh() }
                }
                .workspaceButtonStyle()
                .disabled(model.isAuthorizing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func table(_ processes: [LocalProcess]) -> some View {
        Table(processes, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Process", value: \.name) { process in
                LocalProcessLabel(title: process.name, icon: model.applicationIcons[process.id])
            }
            .width(min: 112, ideal: 205)
            TableColumn("CPU", value: \.cpuSort) { process in
                percentage(process.cpu)
            }
            .width(min: 49, ideal: 63)
            TableColumn("GPU", value: \.gpuSort) { process in
                percentage(process.gpu)
            }
            .width(min: 49, ideal: 63)
            TableColumn("Memory", value: \.memorySort) { process in
                if let memory = process.memory {
                    Text(Int64(clamping: memory), format: .byteCount(style: .memory)).monospacedDigit()
                } else {
                    missingValue
                }
            }
            .width(min: 64, ideal: 84)
            TableColumn("Kind", value: \.kindLabel)
                .width(min: 49, ideal: 63)
            TableColumn("PID", value: \.pid) { process in
                Text(process.pid, format: .number.grouping(.never)).monospacedDigit()
            }
            .width(min: 38, ideal: 55)
            TableColumn("Threads", value: \.threadSort) { process in
                if let threads = process.threads {
                    Text(threads, format: .number).monospacedDigit()
                } else {
                    missingValue
                }
            }
            .width(min: 53, ideal: 67)
            TableColumn("User", value: \.user) { process in
                Text(process.user).lineLimit(1).help(process.user)
            }
            .width(min: 64, ideal: 120)
        }
        .contextMenu(forSelectionType: LocalProcess.ID.self) { ids in
            if let id = ids.first, let process = processes.first(where: { $0.id == id }), process.canTerminate {
                Button("Quit Process") { Task { await model.terminate(process, signal: .quit) } }
                    .disabled(model.isTerminating || model.isAuthorizing)
                Button("Force Quit", role: .destructive) { pendingForceQuit = process }
                    .disabled(model.isTerminating || model.isAuthorizing)
            }
        }
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
    }

    private func percentage(_ value: Double?) -> some View {
        Group {
            if let value {
                Text(value, format: .percent.precision(.fractionLength(1))).monospacedDigit()
            } else {
                missingValue
            }
        }
    }

    private var missingValue: some View { Text("—").foregroundStyle(.secondary) }

    private func status(count: Int) -> some View {
        let title: LocalizedStringResource = model.isAdministrator ? "Read as Administrator" : "Reload as Administrator"
        return HStack(spacing: 8) {
            Button {
                Task { await model.authorize() }
            } label: {
                Label(title, systemImage: model.isAdministrator ? "checkmark.shield" : "lock.shield")
            }
            .workspaceButtonStyle()
            .controlSize(.small)
            .disabled(model.isAdministrator || model.isAuthorizing || model.isTerminating)
            .help("Administrator access stays available until MacTern quits.")

            Spacer()
            if model.isAuthorizing {
                ProgressView().controlSize(.small)
                Text("Authorizing…").font(.caption).foregroundStyle(.secondary)
            } else if model.hasLoaded {
                Text(count == 1 ? String(localized: "1 process") : String(localized: "\(count) processes"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 32)
    }
}

private extension LocalProcess {
    var cpuSort: Double { cpu ?? -1 }
    var gpuSort: Double { gpu ?? -1 }
    var memorySort: Int64 { memory.map { Int64(clamping: $0) } ?? -1 }
    var threadSort: Int32 { threads ?? -1 }
}
