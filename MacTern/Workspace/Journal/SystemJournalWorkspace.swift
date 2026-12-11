import SwiftUI

struct SystemJournalWorkspace: View {
    private struct Location: Hashable {
        var query = JournalQuery()
        var before: JournalCursor?
    }

    private struct Request: Equatable {
        let location: Location
        let revision: Int
        let autoRefresh: Bool
        let administrator: SSHAdministratorMode?
    }

    private struct Response {
        let location: Location
        var page: JournalPage?
        var issue: String?
    }

    let shell: SSHRemoteShell
    let capabilities: SSHHostCapabilities

    @State private var prefersKernelLog = false
    @State private var kernelBootID: String?
    @State private var administrator: SSHAdministratorMode?
    @State private var isCheckingAdministrator = false
    @State private var administratorIssue: String?
    @State private var location = Location()
    @State private var response: Response?
    @State private var previousCursors: [JournalCursor?] = []
    @State private var revision = 0
    @State private var autoRefresh = false
    @State private var search = ""
    @State private var sourceInput = ""
    @State private var showsSources = false
    @State private var knownSources: [String] = []
    @State private var selectedEntry: JournalEntry?

    private var showsKernelLog: Bool { capabilities.hasKernelLog && (!capabilities.hasJournal || prefersKernelLog) }
    private var showsHistoricalKernelLog: Bool { showsKernelLog && kernelBootID != nil }
    private var canRequestAdministrator: Bool { capabilities.supportsSudo && !capabilities.isRoot && administrator == nil }
    private var logShell: SSHRemoteShell {
        var access = shell
        access.administrator = administrator
        return access
    }
    private var current: Response? { response?.location == location ? response : nil }

    var body: some View {
        let access = logShell
        let request = showsKernelLog ? nil : Request(location: location, revision: revision, autoRefresh: autoRefresh,
                                                     administrator: access.administrator)
        let searchInput = search

        VStack(spacing: 12) {
            heading
            accessControls
            if let administratorIssue {
                notice(administratorIssue, icon: "exclamationmark.triangle")
            }
            if showsKernelLog {
                KernelLogWorkspace(shell: access, hasJournal: capabilities.hasJournal,
                                   revision: revision, autoRefresh: autoRefresh,
                                   retry: { revision += 1 },
                                   requestAdministrator: canRequestAdministrator ? requestAdministrator : nil,
                                   bootID: $kernelBootID)
                    .id(access.administrator != nil)
            } else {
                journalContent
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .task(id: request) {
            if let request { await load(request, using: SystemJournal(shell: access)) }
        }
        .task(id: isCheckingAdministrator) {
            if isCheckingAdministrator { await verifyAdministrator() }
        }
        .task(id: searchInput) {
            guard searchInput != location.query.message else { return }
            do {
                try await Task.sleep(for: .milliseconds(350))
                try Task.checkCancellation()
                applySearch(searchInput)
            } catch { return }
        }
        .sheet(item: $selectedEntry) { entry in
            JournalEntrySheet(journal: SystemJournal(shell: access), summary: entry)
        }
    }

    private var heading: some View {
        WorkspaceControlGroup {
            HStack(spacing: 8) {
                Label(capabilities.hasJournal ? "Journal" : "Kernel Log (dmesg)", systemImage: "doc.text")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }
                    .workspaceButtonStyle()
                    .accessibilityIdentifier("journalRefresh")
                Toggle("Auto-Refresh", systemImage: "clock.arrow.circlepath",
                       isOn: showsHistoricalKernelLog ? .constant(false) : $autoRefresh)
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .help(showsKernelLog ? "Automatically refresh the kernel log every 5 seconds"
                                         : "Automatically refresh the latest page every 5 seconds")
                    .accessibilityIdentifier("journalAutoRefresh")
                    .disabled(showsKernelLog ? showsHistoricalKernelLog : location.before != nil)
            }
        }
    }

    @ViewBuilder
    private var accessControls: some View {
        let canSwitchLogs = capabilities.hasJournal && capabilities.hasKernelLog
        let showsAdministrator = capabilities.isRoot || capabilities.supportsSudo
        if canSwitchLogs || showsAdministrator {
            HStack(spacing: 8) {
                if canSwitchLogs {
                    Picker("Log Type", selection: $prefersKernelLog) {
                        Text(verbatim: "journalctl").tag(false)
                        Text("Kernel Log (dmesg)").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .appAccentTint()
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("journalBackend")
                }
                Spacer(minLength: 0)
                if isCheckingAdministrator {
                    ProgressView().controlSize(.small)
                }
                if showsAdministrator { administratorToggle }
            }
        }
    }

    private var administratorToggle: some View {
        Toggle("Administrator Permissions", isOn: Binding(
            get: { capabilities.isRoot || administrator != nil || isCheckingAdministrator },
            set: { enabled in
                if enabled { requestAdministrator() }
                else { setAdministrator(nil) }
            }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .workspaceControlSurface(interactive: !capabilities.isRoot)
        .disabled(capabilities.isRoot || isCheckingAdministrator)
        .help(capabilities.isRoot ? "This SSH session is already running as root." : "Read logs as an administrator.")
        .accessibilityIdentifier("journalAdministrator")
    }

    private func requestAdministrator() {
        guard canRequestAdministrator, !isCheckingAdministrator else { return }
        administratorIssue = nil
        isCheckingAdministrator = true
    }

    private func verifyAdministrator() async {
        do {
            let mode = try await shell.verifyAdministrator()
            try Task.checkCancellation()
            setAdministrator(mode)
        } catch {
            guard !Task.isCancelled else { return }
            administratorIssue = error.localizedDescription
        }
        isCheckingAdministrator = false
    }

    private func setAdministrator(_ mode: SSHAdministratorMode?) {
        administrator = mode
        administratorIssue = nil
        if mode == nil { kernelBootID = nil }
        location.before = nil
        previousCursors.removeAll()
        knownSources.removeAll()
        selectedEntry = nil
        response = nil
    }

    @ViewBuilder
    private var journalContent: some View {
        filters
        if let page = current?.page, !page.notice.isEmpty {
            notice(page.notice, icon: "info.circle")
        }
        if let issue = current?.issue, current?.page != nil {
            notice(issue, icon: "exclamationmark.triangle")
        }
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary).allowsHitTesting(false)
            }
        footer
    }

    private var filters: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterMenus
                Spacer(minLength: 6)
                searchField.frame(minWidth: 155, idealWidth: 260, maxWidth: 300)
            }
            VStack(alignment: .leading, spacing: 8) {
                searchField
                filterMenus
            }
        }
    }

    private var filterMenus: some View {
        HStack(spacing: 8) {
            Menu {
                Picker("Time Range", selection: filter(\.timeRange)) {
                    ForEach(JournalTimeRange.allCases, id: \.self) { range in
                        Text(range.title).tag(range)
                    }
                }
            } label: {
                Label { Text(location.query.timeRange.title) } icon: { Image(systemName: "calendar") }
            }
            .accessibilityIdentifier("journalTimeRange")

            Menu {
                Picker("Priority", selection: filter(\.priority)) {
                    Text("All Priorities").tag(nil as JournalPriority?)
                    ForEach(JournalPriority.allCases, id: \.self) { priority in
                        Text(priority.filterTitle).tag(priority as JournalPriority?)
                    }
                }
            } label: {
                Label {
                    Text(location.query.priority?.filterTitle ?? "All Priorities")
                } icon: {
                    Image(systemName: "line.3.horizontal.decrease")
                }
            }
            .accessibilityIdentifier("journalPriority")

            Button {
                sourceInput = location.query.source
                showsSources = true
            } label: {
                Label {
                    if location.query.source.isEmpty { Text("All Sources") }
                    else { Text(location.query.source).lineLimit(1).truncationMode(.middle).frame(maxWidth: 140) }
                } icon: {
                    Image(systemName: "square.stack")
                }
            }
            .help("Filter by a service or process")
            .accessibilityIdentifier("journalSource")
            .popover(isPresented: $showsSources, arrowEdge: .bottom) {
                sourcePicker
            }
        }
        .controlSize(.regular)
    }

    private var sourcePicker: some View {
        let candidates = knownSources.filter { sourceInput.isEmpty || $0.localizedStandardContains(sourceInput) }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Log Source").font(.headline)
            TextField("Service name or process identifier", text: $sourceInput)
                .onSubmit { selectSource(sourceInput) }
                .accessibilityIdentifier("journalSourceInput")
            if !candidates.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(candidates, id: \.self) { candidate in
                            Button {
                                selectSource(candidate)
                            } label: {
                                Text(candidate).lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: min(CGFloat(candidates.count) * 27, 180))
            }
            HStack {
                Button("All Sources") { selectSource("") }
                Spacer()
                Button("Apply") { selectSource(sourceInput) }
                    .buttonStyle(.borderedProminent)
                    .appAccentTint()
            }
        }
        .padding(14)
        .frame(width: 305)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search messages", text: $search)
                .textFieldStyle(.plain)
                .onSubmit { applySearch(search) }
                .accessibilityIdentifier("journalSearch")
            if !search.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") {
                    search = ""
                    applySearch("")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 29)
        .workspaceControlSurface()
    }

    @ViewBuilder
    private var content: some View {
        if let page = current?.page {
            if page.entries.isEmpty {
                ContentUnavailableView {
                    Label("No Logs", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(location.query == JournalQuery()
                         ? "The journal contains no entries visible to this SSH account."
                         : "No entries match these filters.")
                } actions: {
                    if location.query != JournalQuery() {
                        Button("Clear Filters", action: clearFilters).workspaceButtonStyle()
                    }
                }
            } else {
                GeometryReader { geometry in
                    entries(page.entries, compact: geometry.size.width < 660)
                }
            }
        } else if let issue = current?.issue {
            ContentUnavailableView {
                Label("Logs Unavailable", systemImage: "exclamationmark.circle")
            } description: {
                Text(issue).textSelection(.enabled)
            } actions: {
                Button("Retry") { revision += 1 }.workspaceButtonStyle()
            }
        } else {
            ProgressView("Loading Logs…")
        }
    }

    private func entries(_ entries: [JournalEntry], compact: Bool) -> some View {
        let groups = Dictionary(grouping: entries) { Calendar.current.startOfDay(for: $0.date) }
        return VStack(spacing: 0) {
            if !compact {
                journalColumns {
                    Text("Time").help("Times are shown in your Mac’s time zone.")
                    Text("Priority")
                    Text("Log Source")
                    Text("Message")
                } trailing: {
                    Color.clear.frame(width: 7, height: 1).accessibilityHidden(true)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                Divider()
            }

            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                        Section {
                            ForEach(groups[day] ?? []) { entry in
                                JournalEntryRow(entry: entry, compact: compact) { selectedEntry = entry }
                                    .contextMenu {
                                        if let message = entry.message {
                                            Button("Copy Message") { copyJournalText(message) }
                                        }
                                        if let source = entry.source {
                                            Button("Filter by This Source") { selectSource(source) }
                                        }
                                    }
                            }
                        } header: {
                            Text(day, format: .dateTime.weekday(.wide).month(.abbreviated).day().year())
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color(nsColor: .windowBackgroundColor))
                        }
                    }
                }
            }
            .id(location)
            .accessibilityIdentifier("journalEntries")
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let page = current?.page {
                Text("Page \(previousCursors.count + 1) · \(page.entries.count) entries")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Newer Logs", systemImage: "chevron.left") {
                guard !previousCursors.isEmpty else { return }
                location.before = previousCursors.removeLast()
            }
            .disabled(previousCursors.isEmpty)
            .accessibilityIdentifier("journalNewer")
            Button("Older Logs", systemImage: "chevron.right") {
                guard let cursor = current?.page?.olderCursor else { return }
                previousCursors.append(location.before)
                location.before = cursor
            }
            .disabled(current?.page?.olderCursor == nil)
            .accessibilityIdentifier("journalOlder")
        }
        .controlSize(.small)
    }

    private func notice(_ message: String, icon: String) -> some View {
        Label(message, systemImage: icon)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(message)
            .textSelection(.enabled)
    }

    private func filter<Value>(_ path: WritableKeyPath<JournalQuery, Value>) -> Binding<Value> {
        Binding(
            get: { location.query[keyPath: path] },
            set: { value in
                var query = location.query
                query[keyPath: path] = value
                apply(query)
            }
        )
    }

    private func apply(_ query: JournalQuery) {
        guard query != location.query else { return }
        previousCursors.removeAll()
        location = Location(query: query)
    }

    private func applySearch(_ input: String) {
        filter(\.message).wrappedValue = filterTerm(input)
    }

    private func selectSource(_ source: String) {
        filter(\.source).wrappedValue = filterTerm(source)
        showsSources = false
    }

    private func filterTerm(_ text: String) -> String {
        String(text.prefix(512)).replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func clearFilters() {
        search = ""
        apply(JournalQuery())
    }

    private func load(_ request: Request, using journal: SystemJournal) async {
        repeat {
            do {
                let page = try await journal.page(matching: request.location.query, before: request.location.before)
                try Task.checkCancellation()
                guard request.administrator == administrator else { return }
                response = Response(location: request.location, page: page)
                let sources = Set(page.entries.flatMap(\.sources))
                let recent = sources.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                knownSources = Array((recent + knownSources.filter { !sources.contains($0) }).prefix(500))
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            } catch {
                guard !Task.isCancelled, request.administrator == administrator else { return }
                response = Response(location: request.location, page: current?.page, issue: error.localizedDescription)
            }
            guard request.autoRefresh, request.location.before == nil else { return }
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
        } while !Task.isCancelled
    }
}

private struct JournalEntryRow: View {
    @Environment(\.appAccentColor) private var accentColor
    let entry: JournalEntry
    let compact: Bool
    let open: () -> Void
    @State private var hovered = false

    private var time: some View {
        Text(entry.date, format: .dateTime.hour().minute(.twoDigits).second(.twoDigits))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    private var source: some View {
        Text(entry.source ?? "—")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(entry.source ?? "")
    }

    private var message: some View {
        Group {
            if let text = entry.message, !text.isEmpty { Text(text) }
            else { Text("No message").foregroundStyle(.secondary) }
        }
        .font(.callout)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        Button(action: open) {
            Group {
                if compact {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 10) {
                                time
                                JournalPriorityBadge(priority: entry.priority)
                                source
                            }
                            message
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        chevron
                    }
                } else {
                    journalColumns {
                        time
                        JournalPriorityBadge(priority: entry.priority)
                        source
                        message
                    } trailing: {
                        chevron
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(hovered ? accentColor.opacity(0.08) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityIdentifier("journalEntry")
        Divider().padding(.leading, 14)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 7)
            .accessibilityHidden(true)
    }
}

private func journalColumns<Time: View, Priority: View, Source: View, Message: View, Trailing: View>(
    @ViewBuilder labels: () -> TupleView<(Time, Priority, Source, Message)>,
    @ViewBuilder trailing: () -> Trailing
) -> some View {
    let (time, priority, source, message) = labels().value
    return HStack(alignment: .firstTextBaseline, spacing: 12) {
        time.frame(width: 82, alignment: .leading)
        priority.frame(width: 84, alignment: .leading)
        source.frame(width: 142, alignment: .leading)
        message.frame(maxWidth: .infinity, alignment: .leading)
        trailing()
    }
}

struct JournalPriorityBadge: View {
    let priority: JournalPriority?

    private var color: Color {
        switch priority {
        case .emergency, .alert, .critical, .error: .red
        case .warning: .orange
        case .notice: .blue
        default: .secondary
        }
    }

    var body: some View {
        Group {
            if let priority {
                Text(priority.title)
            } else {
                Text("—").accessibilityLabel("Unknown Priority")
            }
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .foregroundStyle(color)
        .background(color.opacity(0.10), in: Capsule())
    }
}
