import SwiftUI

struct ServiceJournalSheet: View {
    private struct Request: Hashable {
        var lines = 300
        var timestamps = true
        var cursor: String?
        var revision = UUID()
    }

    let manager: ServiceManager
    let unit: ServiceUnit.ID

    @Environment(\.dismiss) private var dismiss
    @State private var request = Request()
    @State private var previousCursors: [String?] = []
    @State private var response: (request: Request, result: Result<ServiceJournalPage, Error>)?

    private var result: Result<ServiceJournalPage, Error>? {
        guard response?.request == request else { return nil }
        return response?.result
    }

    private var olderCursor: String? {
        guard case .success(let page) = result else { return nil }
        return page.olderThan
    }

    var body: some View {
        let requested = request
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Service Journal").font(.title2.weight(.semibold))
                    HStack(spacing: 5) {
                        Text(unit.name).truncationMode(.middle).textSelection(.enabled)
                        Text("·")
                        Text(unit.scope.title).fixedSize()
                    }
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                controls
            }
            logContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .padding(20)
        .frame(minWidth: 610, idealWidth: 740, minHeight: 365, idealHeight: 475)
        .task(id: requested) { await load(requested) }
    }

    private var controls: some View {
        WorkspaceControlGroup {
            HStack(spacing: 10) {
                Picker("Log Entries", selection: Binding(
                    get: { request.lines },
                    set: { lines in
                        previousCursors.removeAll()
                        request.lines = lines
                        request.cursor = nil
                    }
                )) {
                    ForEach([25, 100, 300, 1_000], id: \.self) { count in
                        Text(count, format: .number).tag(count)
                    }
                }
                .fixedSize()
                Toggle("Timestamps", isOn: $request.timestamps)
                    .fixedSize()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    request.revision = UUID()
                }
                .labelStyle(.iconOnly)
                .workspaceButtonStyle()
                .help("Refresh")
                .disabled(result == nil)
            }
        }
    }

    @ViewBuilder
    private var logContent: some View {
        switch result {
        case .success(let page):
            if !page.text.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if !page.notice.isEmpty {
                        Label(page.notice, systemImage: "exclamationmark.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    LogTextView(output: page.text, startsAtEnd: false, wrapsLines: true)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
                }
            } else {
                ContentUnavailableView {
                    Label(request.cursor == nil ? "No Logs" : "No Older Logs", systemImage: "doc.text")
                } description: {
                    if !page.notice.isEmpty { Text(page.notice).textSelection(.enabled) }
                }
            }
        case .failure(let error):
            ContentUnavailableView {
                Label("Logs Unavailable", systemImage: "exclamationmark.circle")
            } description: {
                Text(error.localizedDescription).textSelection(.enabled)
            }
        case nil:
            ProgressView("Loading Logs…")
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button("Newer Logs", systemImage: "chevron.left") {
                guard !previousCursors.isEmpty else { return }
                request.cursor = previousCursors.removeLast()
            }
            .workspaceButtonStyle()
            .disabled(previousCursors.isEmpty || result == nil)

            Button("Older Logs", systemImage: "chevron.right") {
                guard let olderCursor else { return }
                previousCursors.append(request.cursor)
                request.cursor = olderCursor
            }
            .workspaceButtonStyle()
            .disabled(olderCursor == nil)

            if case .success(let page) = result, !page.text.isEmpty {
                Text("Newest First")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .workspaceButtonStyle(prominent: true)
        }
    }

    private func load(_ requested: Request) async {
        let loaded: Result<ServiceJournalPage, Error>
        do {
            loaded = .success(try await manager.journalPage(for: unit, lines: requested.lines,
                                                            timestamps: requested.timestamps, before: requested.cursor))
        } catch {
            loaded = .failure(error)
        }
        guard !Task.isCancelled else { return }
        response = (requested, loaded)
    }
}
