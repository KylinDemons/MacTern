import AppKit
import SwiftUI

struct FileWorkspace: View {
    let client: SFTPClient
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var directory: RemoteDirectory?
    @State private var address = "."
    @State private var selectedPath: String?
    @State private var issue: String?
    @State private var operation: Task<Void, Never>?
    @State private var activity = ""

    private var selection: RemoteFile? {
        directory?.files.first(where: { $0.path == selectedPath })
    }

    var body: some View {
        VStack(spacing: 0) {
            fileToolbar

            if let issue {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    Text(issue).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { self.issue = nil }
                        .buttonStyle(.link)
                }
                .padding(12)
                .background(.orange.opacity(0.07))
            }

            if let directory, !directory.files.isEmpty {
                fileTable(directory)
            } else {
                ContentUnavailableView {
                    Label(directory == nil ? String(localized: "SFTP Files") : String(localized: "Empty Folder"),
                          systemImage: "folder")
                } description: {
                    if directory != nil {
                        Text("Upload a file or open another folder.")
                    } else if operation == nil {
                        Text("Enter a folder path or refresh to connect.")
                    }
                }
                .frame(maxHeight: .infinity)
            }

            HStack(spacing: 8) {
                if operation != nil {
                    ProgressView().controlSize(.small)
                    Text(activity)
                    Spacer()
                    Button("Cancel") { operation?.cancel() }
                        .workspaceButtonStyle()
                        .controlSize(.small)
                } else {
                    if let directory {
                        Text("\(directory.files.count) items")
                    } else {
                        Text(verbatim: "SFTP")
                    }
                    Spacer()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 15)
            .frame(height: 34)
        }
        .onAppear { if directory == nil, operation == nil { browse(address) } }
        .onDisappear { operation?.cancel() }
    }

    private var fileToolbar: some View {
        WorkspaceControlGroup {
            HStack(spacing: 9) {
                HStack(spacing: 8) {
                    Button("Parent Folder", systemImage: "arrow.up") {
                        if let directory { browse(directory.path + "/..") }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(directory == nil || directory?.path == "/" || operation != nil)

                    TextField("Remote folder", text: $address)
                        .font(.body.monospaced())
                        .textFieldStyle(.plain)
                        .onSubmit { if operation == nil { browse(address) } }

                    Button("Refresh", systemImage: "arrow.clockwise") { browse(directory?.path ?? address) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(operation != nil)
                }
                .padding(.horizontal, 10)
                .frame(height: 29)
                .workspaceControlSurface()

                Button("Upload…", systemImage: "arrow.up.document", action: chooseUpload)
                    .workspaceButtonStyle()
                    .disabled(directory == nil || operation != nil)
                Button("Download…", systemImage: "arrow.down.document", action: chooseDownload)
                    .workspaceButtonStyle()
                    .disabled(selection?.kind != .file || operation != nil)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func fileTable(_ directory: RemoteDirectory) -> some View {
        Table(directory.files, selection: $selectedPath) {
            TableColumn("Name") { entry in
                Label(entry.name, systemImage: icon(entry))
                    .lineLimit(1)
                    .help(entry.name)
            }
            TableColumn("Size") { entry in
                if entry.kind == .file, let size = entry.size {
                    Text(Int64(clamping: size), format: .byteCount(style: .file))
                        .monospacedDigit()
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .width(92)
            TableColumn("Modified") { entry in
                if let modified = entry.modified {
                    Text(modified, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                        .foregroundStyle(.secondary)
                }
            }
            .width(min: 145, ideal: 190)
        }
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
        .contextMenu(forSelectionType: String.self) { paths in
            if operation == nil, let item = entry(for: paths, in: directory) {
                if item.kind == .directory {
                    Button("Open Folder") { browse(item.path) }
                } else if item.kind == .file {
                    Button("Download…") { chooseDownload(item) }
                }
            }
        } primaryAction: { paths in
            guard operation == nil, let item = entry(for: paths, in: directory) else { return }
            if item.kind == .directory { browse(item.path) }
        }
    }

    private func entry(for paths: Set<String>, in directory: RemoteDirectory) -> RemoteFile? {
        guard paths.count == 1, let path = paths.first else { return nil }
        return directory.files.first { $0.path == path }
    }

    private func icon(_ entry: RemoteFile) -> String {
        switch entry.kind {
        case .directory: "folder"
        case .file: "doc"
        case .other: "arrow.turn.up.right"
        }
    }

    private func browse(_ path: String) {
        guard !path.isEmpty, !path.contains("\u{0}"), path.utf8.count <= 4096 else {
            issue = String(localized: "Enter a valid remote folder path.")
            return
        }
        run(String(localized: "Reading remote folder…")) {
            show(try await client.list(path))
        }
    }

    private func show(_ result: RemoteDirectory) {
        directory = result
        address = result.path
        selectedPath = nil
    }

    private func chooseUpload() {
        guard let directory else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Upload")
        guard panel.runModal() == .OK, let file = panel.url else { return }
        run(String(localized: "Uploading \(file.lastPathComponent)…")) {
            try await client.upload(file, into: directory.path)
            show(try await client.list(directory.path))
        }
    }

    private func chooseDownload() {
        if let selection { chooseDownload(selection) }
    }

    private func chooseDownload(_ entry: RemoteFile) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        panel.prompt = String(localized: "Download")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(String(localized: "Downloading \(entry.name)…")) {
            try await client.download(entry, to: url)
        }
    }

    private func run(_ label: String, action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        activity = label
        issue = nil
        operation = Task {
            defer { operation = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }
}
