import SwiftUI

struct ServiceInspector<ActionMenu: View, Actions: View>: View {
    private struct JournalRequest: Equatable {
        let id: ServiceUnit.ID
        let sampleID: UUID
    }

    let unit: ServiceUnit
    let manager: ServiceManager
    let sampleID: UUID
    let operationInProgress: Bool
    @ViewBuilder let actionMenu: () -> ActionMenu
    @ViewBuilder let actions: () -> Actions
    let openJournal: () -> Void
    let close: () -> Void

    @State private var journal: String?
    @State private var journalIssue: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                        GridRow {
                            metric("Startup", value: unit.startup.isEmpty ? "—" : unit.startup, symbol: "power")
                            metric("Type", value: unit.id.type, symbol: "square.stack")
                        }
                        GridRow {
                            metric("Scope", value: String(localized: unit.id.scope.title), symbol: "person.crop.circle")
                            metric("Memory", value: unit.memoryLabel, symbol: "memorychip")
                        }
                    }
                    journalPreview
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .workspaceBottomBar {
                WorkspaceControlGroup {
                    HStack(spacing: 8, content: actions)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
        }
        .background(.background.secondary)
        .task(id: JournalRequest(id: unit.id, sampleID: sampleID)) { await readJournal() }
        .accessibilityIdentifier("serviceInspector")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                ServiceStateDot(state: unit.state)
                Text(unit.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if operationInProgress { ProgressView().controlSize(.small) }
                actionMenu()
                Button("Close Details", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .workspaceButtonStyle()
                    .help("Close Details")
            }
            if !unit.description.isEmpty, unit.description != unit.name {
                Text(unit.description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            HStack(spacing: 5) {
                Text(unit.stateDescription).foregroundStyle(unit.state.color)
                if unit.elapsed != nil {
                    Text("·")
                    Text(unit.elapsedLabel).monospacedDigit()
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private func metric(_ title: LocalizedStringResource, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(value)
        }
        .workspaceCard()
    }

    private var journalPreview: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Recent Journal", systemImage: "text.alignleft")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Full Journal", systemImage: "macwindow", action: openJournal)
                    .workspaceButtonStyle()
                    .controlSize(.small)
            }
            if let journal {
                if journal.isEmpty {
                    Text("No journal entries").foregroundStyle(.secondary)
                } else {
                    Text(journal)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let journalIssue {
                Label(journalIssue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                ProgressView("Reading journal…").controlSize(.small)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func readJournal() async {
        journal = nil
        journalIssue = nil
        do {
            let output = try await manager.journalPreview(for: unit.id)
            if !Task.isCancelled { journal = output }
        } catch {
            if !Task.isCancelled { journalIssue = error.localizedDescription }
        }
    }
}

struct ServiceDocumentSheet: View {
    let manager: ServiceManager
    let document: ServiceDocument
    let unit: ServiceUnit.ID

    @Environment(\.dismiss) private var dismiss
    @State private var output: String?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Label(document.title, systemImage: document.symbol)
                    .font(.title3.weight(.semibold))
                Text(unit.name).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            .padding(18)
            Divider()
            Group {
                if let issue {
                    ContentUnavailableView {
                        Label("Couldn’t Read Unit", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(issue).textSelection(.enabled)
                    }
                } else if let output {
                    ScrollView([.vertical, .horizontal]) {
                        Text(output)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .workspaceButtonStyle(prominent: true)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 560, idealWidth: 680, minHeight: 360, idealHeight: 475)
        .task {
            do {
                output = try await manager.document(document, for: unit)
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}
