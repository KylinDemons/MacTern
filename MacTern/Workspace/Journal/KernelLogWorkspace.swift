import SwiftUI

struct KernelLogWorkspace: View {
    private struct Request: Equatable {
        let bootID: String?
        let revision: Int
        let autoRefresh: Bool
    }

    private struct Response {
        let bootID: String?
        var output: String?
        var issue: (any Error)?
    }

    let shell: SSHRemoteShell
    let hasJournal: Bool
    let revision: Int
    let autoRefresh: Bool
    let retry: () -> Void
    let requestAdministrator: (() -> Void)?
    @Binding var bootID: String?

    @State private var search = ""
    @State private var response: Response?
    @State private var history: Result<[KernelLogBoot], any Error>?

    private var current: Response? { response?.bootID == bootID ? response : nil }

    var body: some View {
        let request = Request(bootID: bootID, revision: revision, autoRefresh: autoRefresh && bootID == nil)
        let visible = visibleOutput

        HStack(spacing: 8) {
            bootSelector
            Spacer(minLength: 6)
            TextField("Search messages", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 300)
                .accessibilityIdentifier("kernelLogSearch")
            Button("Copy", systemImage: "doc.on.doc") {
                if let visible { copyJournalText(visible) }
            }
            .workspaceButtonStyle()
            .disabled(visible?.isEmpty != false)
            .accessibilityIdentifier("kernelLogCopy")
        }
        if let issue = current?.issue, current?.output != nil {
            Label(issue.localizedDescription, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        content(visible)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary).allowsHitTesting(false)
            }
            .task(id: request) { await load(request) }
            .task(id: revision) {
                if hasJournal { await loadBootHistory() }
            }
    }

    @ViewBuilder
    private var bootSelector: some View {
        if hasJournal {
            let boots = (try? history?.get()) ?? []
            Menu {
                Picker("Boot", selection: $bootID) {
                    Text("Current Boot").tag(nil as String?)
                    Section("Previous Boots (journalctl)") {
                        ForEach(boots) { boot in
                            bootTitle(boot).tag(Optional(boot.id))
                        }
                    }
                }
                switch history {
                case nil:
                    Text("Loading Boot History…")
                case .success where boots.isEmpty:
                    Text("No previous boots are available.")
                case .failure(let error):
                    Text("Boot History Unavailable")
                    if (error as? KernelLogFailure) == .permissionDenied, let requestAdministrator {
                        Button("Retry as Administrator", action: requestAdministrator)
                    } else {
                        Button("Retry", action: retry)
                    }
                case .success:
                    EmptyView()
                }
            } label: {
                Label {
                    if let boot = boots.first(where: { $0.id == bootID }) { bootTitle(boot) }
                    else { Text(bootID == nil ? "Current Boot" : "Previous Boot") }
                } icon: { Image(systemName: "calendar") }
            }
            .fixedSize()
            .accessibilityIdentifier("kernelLogBoot")
        } else {
            Label("Current Boot", systemImage: "calendar")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func bootTitle(_ boot: KernelLogBoot) -> Text {
        if let firstEntry = boot.firstEntry {
            return Text(firstEntry, format: .dateTime.year().month().day().hour().minute().second())
        }
        return Text(boot.id.prefix(8))
    }

    private var emptyLogMessage: LocalizedStringKey {
        if current?.output?.isEmpty == false { return "No entries match these filters." }
        return bootID == nil ? "The kernel log is empty." : "No kernel logs were retained for this boot."
    }

    @ViewBuilder
    private func content(_ visible: String?) -> some View {
        if let visible {
            if visible.isEmpty {
                ContentUnavailableView {
                    Label("No Logs", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(emptyLogMessage)
                }
            } else {
                LogTextView(output: visible, wrapsLines: true)
            }
        } else if let issue = current?.issue {
            ContentUnavailableView {
                Label("Logs Unavailable", systemImage: "exclamationmark.circle")
            } description: {
                Text(issue.localizedDescription).textSelection(.enabled)
            } actions: {
                if (issue as? KernelLogFailure) == .permissionDenied, let requestAdministrator {
                    Button("Retry as Administrator", action: requestAdministrator).workspaceButtonStyle()
                } else {
                    Button("Retry", action: retry).workspaceButtonStyle()
                }
            }
        } else {
            ProgressView("Loading Logs…")
        }
    }

    private var searchTerm: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visibleOutput: String? {
        guard let output = current?.output else { return nil }
        let term = searchTerm
        if term.isEmpty { return output }
        return output.split(whereSeparator: \.isNewline).filter { $0.localizedStandardContains(term) }.joined(separator: "\n")
    }

    private func loadBootHistory() async {
        do {
            let boots = try await KernelLog(shell: shell).previousBoots()
            try Task.checkCancellation()
            history = .success(boots)
        } catch {
            if !Task.isCancelled { history = .failure(error) }
        }
    }

    private func load(_ request: Request) async {
        let log = KernelLog(shell: shell)
        var next = Response(bootID: request.bootID, output: current?.output)
        response = next
        repeat {
            do {
                let snapshot = try await log.read(bootID: request.bootID)
                try Task.checkCancellation()
                guard request.bootID == bootID else { return }
                next.output = snapshot
                next.issue = nil
                response = next
            } catch {
                guard !Task.isCancelled, request.bootID == bootID else { return }
                next.issue = error
                response = next
                if error is KernelLogFailure || error is SSHAdministratorFailure { return }
            }
            guard request.autoRefresh else { return }
            do {
                try await Task.sleep(for: .seconds(5))
            } catch { return }
        } while !Task.isCancelled
    }
}
