import SwiftUI

struct WorkbenchTerminalPicker: View {
    struct Option: Identifiable {
        let id: WorkbenchTerminalChoice
        let title: String
        let detail: String
        let icon: String
    }

    let sessions: [Option]
    let newTerminals: [Option]
    let add: ([WorkbenchTerminalChoice]) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusesSearch: Bool
    @State private var search = ""
    @State private var selection: Set<WorkbenchTerminalChoice> = []

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingSessions = matching(sessions, query: query)
        let matchingNewTerminals = matching(newTerminals, query: query)
        let visibleIDs = Set((matchingSessions + matchingNewTerminals).map(\.id))
        let chosen = (sessions + newTerminals).map(\.id).filter { selection.contains($0) }

        VStack(alignment: .leading, spacing: 13) {
            Text("Add Terminal")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search Terminals", text: $search)
                    .focused($focusesSearch)
                Button(query.isEmpty ? "Select All" : "Select Results") { selection.formUnion(visibleIDs) }
                    .disabled(visibleIDs.isSubset(of: selection))
                Button("Clear Selection") { selection.removeAll() }
                    .disabled(chosen.isEmpty)
            }
            .controlSize(.small)

            Group {
                if visibleIDs.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    List {
                        if !matchingSessions.isEmpty {
                            Section("Open Sessions") {
                                ForEach(matchingSessions, content: row)
                            }
                        }
                        if !matchingNewTerminals.isEmpty {
                            Section("New Session") {
                                ForEach(matchingNewTerminals, content: row)
                            }
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                }
            }
            .frame(height: 300)
            .background(.background, in: .rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            HStack {
                Text("Selected: \(chosen.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Selected Terminals") { add(chosen) }
                    .keyboardShortcut(.defaultAction)
                    .workspaceButtonStyle(prominent: true)
                    .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 550)
        .task { focusesSearch = true }
    }

    private func matching(_ options: [Option], query: String) -> [Option] {
        guard !query.isEmpty else { return options }
        return options.filter { $0.title.localizedStandardContains(query) || $0.detail.localizedStandardContains(query) }
    }

    private func row(_ option: Option) -> some View {
        Toggle(isOn: Binding(get: { selection.contains(option.id) }, set: { checked in
            if checked { selection.insert(option.id) } else { selection.remove(option.id) }
        })) {
            HStack(spacing: 8) {
                Image(systemName: option.icon)
                    .foregroundStyle(.appAccent)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.title).lineLimit(1)
                    Text(option.detail).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 3)
    }
}
