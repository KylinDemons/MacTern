import SwiftUI

struct RemoteProcessWorkspace: View {
    private struct PollRequest: Equatable {
        let interval: ProcessRefreshInterval
        let revision: UUID
        let administrator: SSHAdministratorMode?
    }

    let host: HostProfile
    let ssh: OpenSSH
    let capabilities: SSHHostCapabilities

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @AppStorage("sshProcessRefreshInterval") private var refreshInterval = ProcessRefreshInterval.twoSeconds
    @State private var refreshRevision = UUID()
    @State private var snapshot: [RemoteProcess]?
    @State private var isRefreshing = false
    @State private var issue: String?
    @State private var query = ""
    @State private var sortOrder = [KeyPathComparator(\RemoteProcess.cpuSort, order: .reverse)]
    @State private var selection: RemoteProcess.ID?
    @State private var inspectedProcess: RemoteProcess?
    @State private var sudoMode: SSHAdministratorMode?
    @State private var showsKernelThreads = false
    @State private var confirmsAdministrator = false
    @State private var pendingForceEnd: RemoteProcess?
    @State private var operation: Task<Void, Never>?
    @State private var operationFailure: String?
    @State private var isVerifyingAdministrator = false

    private var administrator: SSHAdministratorMode? { capabilities.isRoot ? nil : sudoMode }
    private var administratorEnabled: Bool { capabilities.isRoot || administrator != nil }

    private var shell: SSHRemoteShell {
        SSHRemoteShell(host: host, ssh: ssh, administrator: administrator)
    }

    private func displayedProcesses(from visibleProcesses: [RemoteProcess]) -> [RemoteProcess] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = search.isEmpty ? visibleProcesses : visibleProcesses.filter {
            $0.name.localizedStandardContains(search) || $0.user.localizedStandardContains(search)
                || String($0.pid).contains(search) || String($0.parentPID).contains(search)
        }
        return filtered.sorted(using: sortOrder + [
            KeyPathComparator(\RemoteProcess.name, comparator: .localizedStandard), KeyPathComparator(\RemoteProcess.pid)
        ])
    }

    var body: some View {
        let availableProcesses = snapshot ?? []
        let visibleProcesses = showsKernelThreads ? availableProcesses : availableProcesses.filter { !$0.isKernelThread }
        let processes = displayedProcesses(from: visibleProcesses)
        let request = PollRequest(interval: refreshInterval, revision: refreshRevision,
                                  administrator: administrator)
        VStack(spacing: 0) {
            ProcessWorkspaceControls(query: $query, interval: $refreshInterval,
                                     searchHelp: "Search by process name, PID, parent PID, or user.",
                                     refreshDisabled: false) {
                if !isRefreshing { refreshRevision = UUID() }
            }
            if snapshot != nil {
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                table(processes)
                    .overlay {
                        if visibleProcesses.isEmpty {
                            ContentUnavailableView("No Visible Processes", systemImage: "list.bullet.rectangle")
                        } else if processes.isEmpty {
                            ContentUnavailableView("No Matching Processes", systemImage: "magnifyingglass")
                        }
                    }
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn’t Read Remote Processes", systemImage: "exclamationmark.circle")
                } description: {
                    Text(issue).textSelection(.enabled)
                }
            } else {
                ProgressView("Reading remote processes…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            status(count: processes.count)
        }
        .task(id: request) {
            let access = SSHRemoteShell(host: host, ssh: ssh, administrator: request.administrator)
            await poll(every: request.interval.duration, using: access)
        }
        .onDisappear { operation?.cancel() }
        .onChange(of: showsKernelThreads) { _, showing in
            if !showing, let selection, snapshot?.contains(where: { $0.id == selection && $0.isKernelThread }) == true {
                self.selection = nil
            }
        }
        .sheet(item: $inspectedProcess) { process in
            RemoteProcessDetails(process: process, shell: shell)
        }
        .alert("Enable Administrator Permissions?", isPresented: $confirmsAdministrator) {
            Button("Cancel", role: .cancel) {}
            Button("Enable", action: enableAdministrator)
        } message: {
            Text("Process listings and signals will run as root on this host.")
        }
        .alert("Force End Process?", isPresented: Binding(
            get: { pendingForceEnd != nil },
            set: { if !$0 { pendingForceEnd = nil } }
        ), presenting: pendingForceEnd) { process in
            Button("Cancel", role: .cancel) {}
            Button(role: .destructive) { send(.forceEnd, to: process) } label: { Text(RemoteProcessSignal.forceEnd.title) }
        } message: { process in
            Text("Forcibly ending \(process.name) (PID \(process.pid)) may lose unsaved work.")
        }
        .alert("Couldn’t Complete Process Operation", isPresented: Binding(
            get: { operationFailure != nil },
            set: { if !$0 { operationFailure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(operationFailure ?? "")
        }
    }

    private func table(_ processes: [RemoteProcess]) -> some View {
        Table(processes, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Process", value: \.name) { process in
                Text(process.name).lineLimit(1).help(process.name)
            }
            .width(min: 90, ideal: 180)
            TableColumn("CPU", value: \.cpuSort) { process in
                percentage(process.cpu).help("CPU time as a percentage of the process’s elapsed time.")
            }
            .width(min: 45, ideal: 58)
            TableColumn("RSS", value: \.residentMemorySort) { process in
                if let memory = process.residentMemory {
                    Text(memory, format: .byteCount(style: .memory)).monospacedDigit()
                        .help("Resident memory")
                } else {
                    missingValue
                }
            }
            .width(min: 50, ideal: 76)
            TableColumn("Memory %", value: \.memoryShareSort) { process in
                percentage(process.memoryShare)
            }
            .width(min: 54, ideal: 64)
            TableColumn("Status", value: \.state) { process in
                if let state = process.stateName {
                    Text(process.state).help(Text(state))
                } else {
                    Text(process.state)
                }
            }
            .width(min: 38, ideal: 52)
            TableColumn("PID", value: \.pid) { process in
                Text(process.pid, format: .number.grouping(.never)).monospacedDigit()
            }
            .width(min: 46, ideal: 59)
            TableColumn("PPID", value: \.parentPID) { process in
                Text(process.parentPID, format: .number.grouping(.never)).monospacedDigit()
                    .help("Parent PID")
            }
            .width(min: 46, ideal: 59)
            TableColumn("Threads", value: \.threadsSort) { process in
                if let threads = process.threads {
                    Text(threads, format: .number).monospacedDigit()
                } else {
                    missingValue
                }
            }
            .width(min: 45, ideal: 61)
            TableColumn("User", value: \.user) { process in
                Text(process.user).lineLimit(1).help(process.user)
            }
            .width(min: 58, ideal: 115)
        }
        .contextMenu(forSelectionType: RemoteProcess.ID.self) { ids in
            if let process = processes.first(where: { ids.contains($0.id) }) {
                Button("Process Details") { inspectedProcess = process }
                if !process.isKernelThread {
                    Divider()
                    Button(role: .destructive) { send(.stop, to: process) } label: {
                        Label(RemoteProcessSignal.stop.title, systemImage: "stop.circle")
                    }
                    .disabled(operation != nil)
                    Button(role: .destructive) { pendingForceEnd = process } label: {
                        Label(RemoteProcessSignal.forceEnd.title, systemImage: "xmark.octagon")
                    }
                    .disabled(operation != nil)
                }
            }
        } primaryAction: { ids in
            inspectedProcess = processes.first(where: { ids.contains($0.id) })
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
        HStack(spacing: 8) {
            administratorToggle
            Toggle("Show Kernel Threads", isOn: $showsKernelThreads)
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .workspaceControlSurface(interactive: true)
            if isVerifyingAdministrator {
                ProgressView().controlSize(.small)
                Text("Checking administrator permissions…")
            }
            Spacer()
            if snapshot != nil {
                Text(count == 1 ? String(localized: "1 process") : String(localized: "\(count) processes"))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 38)
    }

    private var administratorToggle: some View {
        HStack {
            Toggle("Administrator Permissions", isOn: Binding(
                get: { administratorEnabled },
                set: { enabled in
                    guard !capabilities.isRoot else { return }
                    if enabled, !capabilities.supportsSudo {
                        operationFailure = SSHAdministratorFailure.sudoMissing.localizedDescription
                    } else if enabled {
                        confirmsAdministrator = true
                    } else {
                        setAdministrator(nil)
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(capabilities.isRoot ? .gray : .red)
            .disabled(capabilities.isRoot || operation != nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .workspaceControlSurface(interactive: !capabilities.isRoot)
        .help(capabilities.isRoot
              ? Text("This SSH session is already running as root.")
              : Text("Read and end remote processes as an administrator."))
    }

    private func poll(every interval: Duration, using access: SSHRemoteShell) async {
        while !Task.isCancelled {
            await refresh(using: access)
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    private func refresh(using access: SSHRemoteShell) async {
        isRefreshing = true
        defer { if !Task.isCancelled { isRefreshing = false } }
        do {
            let processes = try await RemoteProcessInventory.read(using: access)
            try Task.checkCancellation()
            guard access.administrator == administrator else { return }
            snapshot = processes
            if let selection, !processes.contains(where: { $0.id == selection }) { self.selection = nil }
            issue = nil
        } catch {
            guard !Task.isCancelled, access.administrator == administrator else { return }
            if administrator != nil, error is SSHAdministratorFailure {
                setAdministrator(nil)
                operationFailure = error.localizedDescription
            } else {
                issue = failureMessage(error, using: access)
            }
        }
    }

    private func enableAdministrator() {
        guard !capabilities.isRoot, operation == nil else { return }
        let access = shell
        isVerifyingAdministrator = true
        runOperation(using: access) {
            let mode = try await access.verifyAdministrator()
            try Task.checkCancellation()
            setAdministrator(mode)
        }
    }

    private func setAdministrator(_ mode: SSHAdministratorMode?) {
        sudoMode = mode
        snapshot = nil
        issue = nil
        selection = nil
        inspectedProcess = nil
        pendingForceEnd = nil
    }

    private func send(_ signal: RemoteProcessSignal, to process: RemoteProcess) {
        guard !process.isKernelThread else { return }
        let access = shell
        runOperation(using: access) {
            try await RemoteProcessInventory.send(signal, to: process.id, using: access)
            refreshRevision = UUID()
        }
    }

    private func runOperation(using access: SSHRemoteShell, _ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        operation = Task {
            defer {
                isVerifyingAdministrator = false
                operation = nil
            }
            do {
                try await action()
            } catch {
                guard !Task.isCancelled else { return }
                if administrator != nil, error is SSHAdministratorFailure { setAdministrator(nil) }
                operationFailure = failureMessage(error, using: access)
            }
        }
    }

    private func failureMessage(_ error: Error, using access: SSHRemoteShell) -> String {
        let message = error.localizedDescription
        if !capabilities.isRoot, access.administrator == nil, RemoteFileFailure.isPermissionDenied(error) {
            return message + "\n\n" + capabilities.administratorPermissionHint
        }
        return message
    }
}

private extension RemoteProcess {
    var cpuSort: Double { cpu ?? -1 }
    var memoryShareSort: Double { memoryShare ?? -1 }
    var residentMemorySort: Int64 { residentMemory ?? -1 }
    var threadsSort: Int32 { threads ?? -1 }
}

private struct RemoteProcessDetails: View {
    let process: RemoteProcess
    let shell: SSHRemoteShell

    @Environment(\.dismiss) private var dismiss
    @State private var command: String?
    @State private var readingCommand = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(process.name)
                .font(.headline)
                .textSelection(.enabled)
                .padding([.horizontal, .top], 20)

            Form {
                LabeledContent("PID", value: String(process.pid))
                LabeledContent("Parent PID", value: String(process.parentPID))
                LabeledContent("User", value: process.user)
                if process.isKernelThread {
                    LabeledContent("Kind", value: String(localized: "Kernel Thread"))
                }
                LabeledContent("Status", value: process.stateName.map { String(localized: $0) + " (\(process.state))" } ?? process.state)
                LabeledContent("Virtual Memory", value: process.virtualMemory?.formatted(.byteCount(style: .memory)) ?? "—")
                LabeledContent("CPU Time", value: process.cpuTime ?? "—")
                LabeledContent("Elapsed Time", value: process.elapsed ?? "—")
                LabeledContent("Priority", value: process.priority.map(String.init) ?? "—")
                LabeledContent("Nice", value: process.nice.map(String.init) ?? "—")
                LabeledContent("TTY", value: process.terminal ?? "—")
                Section("Command Line") {
                    if let command, !command.isEmpty {
                        Text(command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    } else if readingCommand {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Command Line Unavailable").foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(width: 520, height: 550)
        .task {
            command = try? await RemoteProcessInventory.commandLine(for: process.id, using: shell)
            readingCommand = false
        }
    }
}
