import SwiftUI

struct ServiceUnitTable<ActionButton: View, ContextActions: View>: View {
    let units: [ServiceUnit]
    let compact: Bool
    @Binding var selection: ServiceUnit.ID?
    @ViewBuilder let actionButton: (ServiceUnit) -> ActionButton
    @ViewBuilder let contextActions: (ServiceUnit) -> ContextActions

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass

    var body: some View {
        Group {
            if compact {
                Table(of: ServiceUnit.self, selection: $selection) {
                    nameColumn
                    menuColumn
                } rows: { rows }
            } else {
                Table(of: ServiceUnit.self, selection: $selection) {
                    nameColumn
                    column("Type", width: 61) { Text($0.id.type) }
                    column("Scope", width: 62) { Text($0.id.scope.title) }
                    column("Startup", width: 93) { Text($0.startup.isEmpty ? "—" : $0.startup).help($0.startup) }
                    column("Memory", width: 73) { Text($0.memoryLabel).monospacedDigit() }
                    column("Time in State", width: 97) { Text($0.elapsedLabel).monospacedDigit() }
                    menuColumn
                } rows: { rows }
            }
        }
        .contextMenu(forSelectionType: ServiceUnit.ID.self) { ids in
            if let unit = units.first(where: { ids.contains($0.id) }) { contextActions(unit) }
        }
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
        .accessibilityIdentifier("serviceUnitTable")
    }

    private var nameColumn: TableColumn<ServiceUnit, Never, some View, Text> {
        TableColumn("Unit", content: unitName)
            .width(min: compact ? 130 : 165, ideal: 285)
    }

    private var menuColumn: TableColumn<ServiceUnit, Never, ActionButton, Text> {
        TableColumn("", content: actionButton).width(58)
    }

    private func column<Cell: View>(_ title: LocalizedStringResource, width: CGFloat,
                                    @ViewBuilder content: @escaping (ServiceUnit) -> Cell)
        -> TableColumn<ServiceUnit, Never, some View, Text> {
        TableColumn(title) { unit in
            content(unit).font(.callout).lineLimit(1)
        }
        .width(min: width, ideal: width, max: width + 45)
    }

    @TableRowBuilder<ServiceUnit>
    private var rows: some TableRowContent<ServiceUnit> {
        let attention = units.filter { $0.state.needsAttention }
        let normal = units.filter { !$0.state.needsAttention }
        if !attention.isEmpty {
            Section {
                ForEach(attention.filter { $0.state == .failed } + attention.filter { $0.state != .failed }) {
                    TableRow($0)
                }
            } header: {
                Label("Needs Attention", systemImage: "exclamationmark.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
            }
        }
        if !normal.isEmpty {
            if attention.isEmpty {
                ForEach(normal) { TableRow($0) }
            } else {
                Section("Other Units") {
                    ForEach(normal) { TableRow($0) }
                }
            }
        }
    }

    private func unitName(_ unit: ServiceUnit) -> some View {
        HStack(spacing: 9) {
            ServiceStateDot(state: unit.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(unit.name).font(.callout.weight(.medium)).truncationMode(.middle)
                if unit.state.needsAttention {
                    Text(unit.stateDescription)
                        .font(.caption)
                        .foregroundStyle(unit.state.color)
                } else if compact {
                    HStack(spacing: 4) {
                        Text(unit.id.type)
                        Text("·")
                        Text(unit.id.scope.title)
                        if !unit.startup.isEmpty {
                            Text("·")
                            Text(unit.startup)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if !unit.description.isEmpty && unit.description != unit.name {
                    Text(unit.description).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if compact {
                Text(unit.elapsedLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .frame(minHeight: 35)
        .help(unit.name)
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(unit.state.title))
    }
}

struct ServiceStateDot: View {
    let state: ServiceState

    var body: some View {
        Circle()
            .fill(state.color)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }
}

extension ServiceState {
    var color: Color {
        switch self {
        case .active, .reloading, .refreshing: .green
        case .failed: .red
        case .activating, .deactivating, .maintenance: .orange
        case .inactive, .unknown: .secondary
        }
    }
}

extension ServiceUnit {
    var memoryLabel: String {
        memory?.formatted(.byteCount(style: .memory)) ?? "—"
    }

    var elapsedLabel: String {
        guard let elapsed else { return "—" }
        let units: Set<Duration.UnitsFormatStyle.Unit> = elapsed < .seconds(60)
            ? [.seconds] : [.days, .hours, .minutes, .seconds]
        let duration = elapsed.formatted(.units(allowed: units, width: .abbreviated,
                                                maximumUnitCount: 1, zeroValueUnits: .show(length: 1)))
        switch state {
        case .active, .reloading, .refreshing: return String(localized: "Up \(duration)")
        case .inactive, .failed: return String(localized: "Down \(duration)")
        default: return duration
        }
    }

    var stateDescription: String {
        var parts = [String(localized: state.title)]
        if !substate.isEmpty, ServiceState(rawValue: substate) != state {
            parts.append(substate)
        }
        if !result.isEmpty, result != "success", result != substate {
            parts.append(result)
        }
        if let exitStatus, exitStatus != 0 {
            switch result {
            case "exit-code": parts.append(String(localized: "Status \(exitStatus)"))
            case "signal", "core-dump": parts.append(String(localized: "Signal \(exitStatus)"))
            default: break
            }
        }
        return parts.joined(separator: " · ")
    }
}
