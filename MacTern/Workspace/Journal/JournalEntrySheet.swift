import SwiftUI

struct JournalEntrySheet: View {
    let journal: SystemJournal
    let summary: JournalEntry

    @Environment(\.dismiss) private var dismiss
    @State private var detail: JournalEntryDetail?
    @State private var issue: String?
    @State private var showsFields = false

    private var entry: JournalEntry { detail?.entry ?? summary }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Log Entry").font(.title2.weight(.semibold))
                    HStack(spacing: 8) {
                        JournalPriorityBadge(priority: entry.priority)
                        Text(entry.date, format: .dateTime.year().month(.wide).day().hour().minute().second().timeZone())
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Menu("Copy", systemImage: "doc.on.doc") {
                    Button("Copy Message") {
                        if let message = entry.message { copyJournalText(message) }
                    }
                    .disabled(entry.message == nil)
                    Button("Copy JSON") {
                        if let detail { copyJournalText(detail.json) }
                    }
                    .disabled(detail == nil)
                }
                .fixedSize()
                .accessibilityIdentifier("journalCopy")
            }
            .padding(20)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Message").font(.headline)
                        Group {
                            if let message = entry.message, !message.isEmpty { Text(message).textSelection(.enabled) }
                            else { Text("No message").foregroundStyle(.secondary) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .workspaceCard()

                    if let source = entry.source { metadata("Log Source", value: source) }
                    if let host = entry.fields["_HOSTNAME"] { metadata("Hostname", value: host) }
                    if let pid = entry.processID { metadata("PID", value: pid) }
                    if let detail {
                        Divider()
                        DisclosureGroup("Journal Fields", isExpanded: $showsFields) {
                            if showsFields { journalFields(detail.entry.fields) }
                        }
                        .accessibilityIdentifier("journalFields")
                    } else if let issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        ProgressView("Loading Entry Details…").controlSize(.small)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(minWidth: 510, idealWidth: 640, minHeight: 390, idealHeight: 505)
        .task(id: summary.id) {
            do {
                let record = try await journal.detail(for: summary.id)
                try Task.checkCancellation()
                detail = record
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    private func metadata(_ title: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.secondary)
                .frame(width: 105, alignment: .leading)
            Text(value).textSelection(.enabled)
        }
        .font(.callout)
    }

    private func journalFields(_ fields: [String: String]) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(fields.keys.filter { $0 != "MESSAGE" }.sorted(), id: \.self) { key in
                VStack(alignment: .leading, spacing: 3) {
                    Text(key).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(fields[key] ?? "").font(.callout.monospaced()).textSelection(.enabled)
                }
                .padding(.vertical, 7)
                Divider()
            }
        }
        .padding(.top, 8)
    }
}

@MainActor
func copyJournalText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
