import SwiftUI

struct ServiceWorkspace: View {
    @Environment(\.appAccentColor) private var accentColor
    private enum Filter: CaseIterable {
        case failed, active, inactive, disabled

        var title: LocalizedStringResource {
            switch self {
            case .failed: "Failed"
            case .active: "Active"
            case .inactive: "Inactive"
            case .disabled: LocalizedStringResource("service.filter.disabled", defaultValue: "Startup Disabled")
            }
        }

        var color: Color {
            switch self {
            case .failed: .red
            case .active: .green
            case .inactive: .secondary
            case .disabled: .secondary
            }
        }

        func includes(_ unit: ServiceUnit) -> Bool {
            switch self {
            case .failed: unit.state == .failed
            case .active: [.active, .reloading, .refreshing].contains(unit.state)
            case .inactive: unit.state == .inactive
            case .disabled: unit.isDisabled
            }
        }
    }

    private struct ActionRequest: Equatable {
        let action: ServiceAction
        let id: ServiceUnit.ID
    }

    private enum Sheet: Hashable, Identifiable {
        case document(ServiceDocument, ServiceUnit.ID)
        case journal(ServiceUnit.ID)

        var id: Self { self }
    }

    let manager: ServiceManager

    @State private var snapshot: ServiceInventory?
    @State private var refreshID = UUID()
    @State private var sampleID = UUID()
    @State private var isRefreshing = false
    @State private var refreshIssue: String?
    @State private var query = ""
    @State private var scope: ServiceScope?
    @State private var filter: Filter?
    @State private var selection: ServiceUnit.ID?
    @State private var confirmation: ActionRequest?
    @State private var operation: ActionRequest?
    @State private var actionIssue: String?
    @State private var sheet: Sheet?
    @FocusState private var searchFocused: Bool

    private var scopedUnits: [ServiceUnit] {
        (snapshot?.units ?? []).filter { scope == nil || $0.id.scope == scope }
    }

    var body: some View {
        let units = scopedUnits
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchResults = search.isEmpty ? units : units.filter {
            $0.name.localizedStandardContains(search) || $0.description.localizedStandardContains(search)
        }
        let visible = filter.map { searchResults.filter($0.includes) } ?? searchResults
        let selected = visible.first { $0.id == selection }

        VStack(spacing: 0) {
            toolbar
            if snapshot != nil { filters(units) }
            Divider()
            if let refreshIssue, snapshot != nil {
                Label(refreshIssue, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                Divider()
            }
            GeometryReader { geometry in
                let split = geometry.size.width >= 775
                let inspectorWidth = min(max(geometry.size.width * 0.37, 335), 435)
                HStack(spacing: 0) {
                    if split || selected == nil {
                        let compact = geometry.size.width - (selected == nil ? 0 : inspectorWidth) < 710
                        unitList(visible, scopedCount: units.count, searchHasMatches: !searchResults.isEmpty, compact: compact)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if let selected {
                        if split {
                            Divider()
                            details(selected).frame(width: inspectorWidth)
                        } else {
                            details(selected)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: refreshID) { await refresh() }
        .task(id: operation) {
            if let operation { await perform(operation) }
        }
        .onChange(of: selected?.id) { _, current in
            if current == nil { selection = nil }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .document(let document, let unit):
                ServiceDocumentSheet(manager: manager, document: document, unit: unit)
            case .journal(let unit):
                ServiceJournalSheet(manager: manager, unit: unit)
            }
        }
        .alert("Manage Unit", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { request in
            Button("Cancel", role: .cancel) {}
            Button(role: request.action == .restart ? nil : .destructive) {
                operation = request
            } label: {
                Text(request.action.title)
            }
        } message: { request in
            Text(confirmationMessage(request))
        }
        .alert("Couldn’t Complete Service Action", isPresented: Binding(
            get: { actionIssue != nil }, set: { if !$0 { actionIssue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionIssue ?? "")
        }
    }

    private var toolbar: some View {
        WorkspaceControlGroup {
            HStack(spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Services")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: "systemd").font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize()
                Spacer(minLength: 0)
                searchField
                    .frame(minWidth: 125, idealWidth: 220, maxWidth: 265)
                Button {
                    refreshID = UUID()
                } label: {
                    if isRefreshing && snapshot != nil {
                        ProgressView().controlSize(.small).frame(width: 15, height: 15)
                    } else {
                        Image(systemName: "arrow.clockwise").frame(width: 15, height: 15)
                    }
                }
                .workspaceButtonStyle()
                .help("Refresh Services")
                .accessibilityLabel("Refresh Services")
                .disabled(isRefreshing || operation != nil)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search units", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("serviceSearch")
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill", action: clearSearch)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .workspaceControlSurface()
    }

    private func filters(_ units: [ServiceUnit]) -> some View {
        let counts = Filter.allCases.map { option in units.count(where: option.includes) }
        return WorkspaceControlGroup {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    scopePicker
                    statusFilters(counts)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 9) {
                    scopePicker
                    statusFilters(counts)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 11)
    }

    private func statusFilters(_ counts: [Int]) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(zip(Filter.allCases, counts)), id: \.0) { option, count in
                let selected = filter == option
                let tint: Color = option == .failed ? .red : accentColor
                Button {
                    filter = selected ? nil : option
                } label: {
                    HStack(spacing: 5) {
                        if option == .disabled {
                            Image(systemName: "nosign").foregroundStyle(.secondary)
                        } else {
                            Circle().fill(count == 0 ? Color.secondary : option.color).frame(width: 6, height: 6)
                        }
                        Text(option.title)
                        Text(count, format: .number).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.caption.weight(.medium))
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .contentShape(Capsule())
                    .workspaceControlSurface(tint: selected ? tint.opacity(0.35) : nil, interactive: count > 0)
                }
                .buttonStyle(.plain)
                .disabled(count == 0)
                .opacity(count == 0 ? 0.55 : 1)
                .accessibilityLabel(Text(option.title))
                .accessibilityValue(Text(count, format: .number))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
    }

    private var scopePicker: some View {
        Picker("Scope", selection: Binding(get: { scope }, set: changeScope)) {
            Text("All").tag(ServiceScope?.none)
            ForEach(ServiceScope.allCases) { option in
                Text(option.title).tag(Optional(option))
            }
        }
        .pickerStyle(.segmented)
        .appAccentTint()
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier("serviceScope")
    }

    @ViewBuilder
    private func unitList(_ units: [ServiceUnit], scopedCount: Int, searchHasMatches: Bool, compact: Bool) -> some View {
        if let snapshot {
            if scope == .user, let issue = snapshot.userScopeIssue {
                ContentUnavailableView {
                    Label("User Units Unavailable", systemImage: "person.crop.circle.badge.exclamationmark")
                } description: {
                    Text(issue).textSelection(.enabled)
                } actions: {
                    showAllUnitsButton
                }
            } else if units.isEmpty {
                if let scope, scopedCount == 0 {
                    ContentUnavailableView {
                        Label(scope == .user ? "No User Units" : "No System Units", systemImage: "gearshape.2")
                    } actions: {
                        showAllUnitsButton
                    }
                } else if scopedCount == 0 {
                    ContentUnavailableView("No Units", systemImage: "gearshape.2")
                } else {
                    ContentUnavailableView {
                        Label("No Matching Units", systemImage: "magnifyingglass")
                    } description: {
                        if searchHasMatches {
                            Text("Matching units are available in other states.")
                        } else {
                            Text("No unit names or descriptions match your search in this scope.")
                        }
                    } actions: {
                        if searchHasMatches {
                            Button("Clear Status Filter") { filter = nil }
                                .workspaceButtonStyle()
                        } else {
                            Button("Clear Search", action: clearSearch)
                                .workspaceButtonStyle()
                        }
                    }
                }
            } else {
                ServiceUnitTable(units: units, compact: compact, selection: $selection,
                                 actionButton: { rowActions($0) }, contextActions: { menuItems($0) })
            }
        } else if let refreshIssue {
            ContentUnavailableView {
                Label("Couldn’t Read Services", systemImage: "exclamationmark.circle")
            } description: {
                Text(refreshIssue).textSelection(.enabled)
            }
        } else {
            ProgressView("Reading systemd units…")
        }
    }

    private var showAllUnitsButton: some View {
        Button("Show All Units") {
            scope = nil
            filter = nil
            query = ""
        }
        .workspaceButtonStyle()
    }

    private func clearSearch() {
        query = ""
        searchFocused = true
    }

    private func changeScope(_ newScope: ServiceScope?) {
        scope = newScope
        clearUnavailableStatusFilter(in: snapshot?.units ?? [], scope: newScope)
    }

    private func clearUnavailableStatusFilter(in units: [ServiceUnit], scope: ServiceScope?) {
        guard let filter else { return }
        if !units.contains(where: { (scope == nil || $0.id.scope == scope) && filter.includes($0) }) {
            self.filter = nil
        }
    }

    private func details(_ unit: ServiceUnit) -> some View {
        ServiceInspector(unit: unit, manager: manager, sampleID: sampleID, operationInProgress: operation?.id == unit.id) {
            rowMenu(unit)
        } actions: {
            if let action = unit.startupAction {
                Button { request(action, for: unit.id) } label: {
                    Label(action.title, systemImage: action.symbol)
                }
                .workspaceButtonStyle()
                .disabled(operation != nil || isRefreshing)
            }
            Button { sheet = .document(.unitFile, unit.id) } label: {
                Label(ServiceDocument.unitFile.title, systemImage: ServiceDocument.unitFile.symbol)
            }
            .workspaceButtonStyle()
            Spacer(minLength: 0)
            if let action = unit.runtimeActions.first {
                Button { request(action, for: unit.id) } label: {
                    Label(action.title, systemImage: action.symbol)
                }
                .workspaceButtonStyle(prominent: action != .stop, regularTint: action == .stop ? .red : nil)
                .disabled(operation != nil || isRefreshing)
            }
        } openJournal: {
            sheet = .journal(unit.id)
        } close: {
            selection = nil
        }
    }

    private func rowMenu(_ unit: ServiceUnit) -> some View {
        Menu {
            menuItems(unit)
        } label: {
            Image(systemName: "ellipsis.circle")
                .imageScale(.medium)
                .frame(width: 21, height: 21)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Unit Actions")
        .accessibilityLabel("Unit Actions")
    }

    private func rowActions(_ unit: ServiceUnit) -> some View {
        HStack(spacing: 7) {
            Spacer(minLength: 0)
            if unit.state == .failed, unit.runtimeActions.contains(.restart) {
                Button { request(.restart, for: unit.id) } label: {
                    Label(ServiceAction.restart.title, systemImage: ServiceAction.restart.symbol)
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(Text(ServiceAction.restart.title))
                .disabled(operation != nil || isRefreshing)
            }
            rowMenu(unit)
        }
    }

    @ViewBuilder
    private func menuItems(_ unit: ServiceUnit) -> some View {
        ForEach(unit.runtimeActions + [unit.startupAction].compactMap { $0 }, id: \.self) { action in
            Button(role: action == .stop || action == .disable ? .destructive : nil) {
                request(action, for: unit.id)
            } label: {
                Label(action.title, systemImage: action.symbol)
            }
            .disabled(operation != nil || isRefreshing)
        }
        if !unit.runtimeActions.isEmpty || unit.startupAction != nil { Divider() }
        Button {
            sheet = .document(.status, unit.id)
        } label: {
            Label(ServiceDocument.status.title, systemImage: ServiceDocument.status.symbol)
        }
        Button("Full Journal", systemImage: "text.alignleft") { sheet = .journal(unit.id) }
        Button {
            sheet = .document(.unitFile, unit.id)
        } label: {
            Label(ServiceDocument.unitFile.title, systemImage: ServiceDocument.unitFile.symbol)
        }
    }

    private func request(_ action: ServiceAction, for id: ServiceUnit.ID) {
        guard operation == nil, !isRefreshing else { return }
        let request = ActionRequest(action: action, id: id)
        if action.needsConfirmation {
            confirmation = request
        } else {
            operation = request
        }
    }

    private func confirmationMessage(_ request: ActionRequest) -> LocalizedStringResource {
        let name = request.id.name
        let scope = String(localized: request.id.scope.title)
        return switch request.action {
        case .stop: "Stop \(name) (\(scope)) now?"
        case .restart: "Restart \(name) (\(scope)) now?"
        case .disable: "Disable automatic startup for \(name) (\(scope))?"
        case .start, .enable: "\(name) (\(scope))"
        }
    }

    private func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let updated = try await manager.inventory()
            try Task.checkCancellation()
            snapshot = updated
            clearUnavailableStatusFilter(in: updated.units, scope: scope)
            refreshIssue = nil
            sampleID = UUID()
        } catch {
            if !Task.isCancelled { refreshIssue = error.localizedDescription }
        }
    }

    private func perform(_ request: ActionRequest) async {
        defer { operation = nil }
        do {
            try await manager.perform(request.action, on: request.id)
        } catch {
            if !Task.isCancelled { actionIssue = error.localizedDescription }
        }
        if !Task.isCancelled { await refresh() }
    }
}
