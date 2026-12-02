import AppKit
import SwiftUI

struct FileWorkspace: View {
    private enum Edit {
        case rename, owner

        var title: LocalizedStringKey {
            switch self {
            case .rename: "Rename"
            case .owner: "Change Owner"
            }
        }

        var field: LocalizedStringKey {
            switch self {
            case .rename: "Name"
            case .owner: "Remote user name or UID"
            }
        }

        func accepts(_ value: String) -> Bool {
            switch self {
            case .rename: RemoteFileShell.isValidName(value)
            case .owner: RemoteFileShell.isValidOwner(value)
            }
        }
    }

    private struct Access {
        let client: any RemoteFileClient
        let shell: RemoteFileShell
        let readsSFTP: Bool
    }

    private let host: HostProfile
    private let ssh: OpenSSH
    private let fileProtocol: SSHFileProtocol
    private let client: any RemoteFileClient
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var directory: RemoteDirectory?
    @State private var address = "."
    @State private var selectedPath: String?
    @State private var issue: String?
    @State private var sftpReadIssue: String?
    @State private var operation: Task<Void, Never>?
    @State private var activity = ""
    @State private var administratorEnabled = false
    @State private var confirmsAdministrator = false
    @State private var visible = false
    @State private var operationFailure: String?
    @State private var clipboard: (file: RemoteFile, move: Bool)?
    @State private var pendingEdit: Edit?
    @State private var editFile: RemoteFile?
    @State private var editValue = ""
    @State private var permissionsFile: RemoteFile?
    @State private var permissionChange: (file: RemoteFile, permissions: RemoteFilePermissions, recursively: Bool)?
    @State private var pendingDelete: RemoteFile?

    init(host: HostProfile, ssh: OpenSSH) {
        self.host = host
        self.ssh = ssh
        fileProtocol = host.sshFileProtocol
        switch fileProtocol {
        case .sftp: client = SFTPClient(host: host, ssh: ssh)
        case .scp: client = SCPClient(host: host, ssh: ssh)
        }
    }

    private var access: Access {
        let shell = RemoteFileShell(host: host, ssh: ssh,
                                    administratorPasswordID: administratorEnabled ? host.sudoPasswordID : nil)
        return Access(client: administratorEnabled ? shell : client, shell: shell,
                      readsSFTP: !administratorEnabled && fileProtocol == .sftp)
    }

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

            if let sftpReadIssue {
                ContentUnavailableView {
                    Label {
                        Text("The SFTP subsystem could not read files")
                    } icon: {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 56))
                            .foregroundStyle(.red)
                    }
                } description: {
                    Text("Check whether openssh-sftp-server or a similar package is installed, or switch to SCP.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .help(sftpReadIssue)
            } else if let directory, !directory.files.isEmpty {
                fileTable(directory)
            } else {
                ContentUnavailableView {
                    Label(directory == nil ? String(localized: "Files") : String(localized: "Empty Folder"),
                          systemImage: "folder")
                } description: {
                    if directory != nil {
                        Text("Upload a file or open another folder.")
                    } else if operation == nil {
                        Text("Enter a folder path or refresh to connect.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .contextMenu {
                    if let directory { pasteButton(into: directory.path) }
                }
            }

            HStack(spacing: 8) {
                if operation != nil {
                    ProgressView().controlSize(.small)
                    Text(activity)
                    Button("Cancel") { operation?.cancel() }
                        .workspaceButtonStyle()
                        .controlSize(.small)
                } else {
                    if let directory, sftpReadIssue == nil {
                        Text("\(directory.files.count) items")
                    } else {
                        Text(verbatim: fileProtocol.title)
                    }
                }
                Spacer()
                administratorToggle
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 15)
            .frame(height: 38)
        }
        .onAppear {
            visible = true
            if directory == nil, operation == nil { browse(address) }
        }
        .onDisappear {
            visible = false
            administratorEnabled = false
            operation?.cancel()
        }
        .sheet(item: $permissionsFile, onDismiss: applyPermissionChange) { file in
            FilePermissionsEditor(file: file) { permissions, recursively in
                permissionChange = (file, permissions, recursively)
            }
        }
        .alert("Enable Administrator Permissions?", isPresented: $confirmsAdministrator) {
            Button("Cancel", role: .cancel) {}
            Button("Enable") { enableAdministrator() }
        } message: {
            Text("File operations will run as root on this host. Use administrator permissions with caution.")
        }
        .alert("File Operation Failed", isPresented: Binding(
            get: { operationFailure != nil },
            set: { if !$0 { operationFailure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(operationFailure ?? "")
        }
        .alert(pendingEdit?.title ?? "Edit", isPresented: Binding(
            get: { pendingEdit != nil },
            set: { if !$0 { pendingEdit = nil } }
        ), presenting: pendingEdit) { edit in
            TextField(edit.field, text: $editValue)
            Button("Cancel", role: .cancel) {}
            Button("Apply") { apply(edit) }
                .disabled(!edit.accepts(editValue))
        } message: { _ in
            Text(verbatim: editFile?.name ?? "")
        }
        .alert("Delete Remote Item?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { file in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { delete(file) }
        } message: { file in
            Text("Permanently delete “\(file.name)” and any contents from the remote host?")
        }
    }

    private var administratorToggle: some View {
        HStack {
            Toggle("Administrator Permissions", isOn: Binding(
                get: { administratorEnabled },
                set: { enabled in
                    if enabled { confirmsAdministrator = true } else { disableAdministrator() }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(.red)
            .disabled(host.sudoPasswordID == nil || (operation != nil && !administratorEnabled))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .workspaceControlSurface(interactive: host.sudoPasswordID != nil)
        .help(host.sudoPasswordID == nil
              ? Text("No administrator password is set. Edit the connection and enter an administrator password.")
              : Text("Operate on remote files as an administrator."))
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

                    if administratorEnabled {
                        Image(systemName: "shield.fill")
                            .accessibilityLabel("Administrator Permissions")
                            .help("Administrator Permissions")
                    }

                    Button("Refresh", systemImage: "arrow.clockwise") { browse(address) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(operation != nil)
                }
                .padding(.horizontal, 10)
                .frame(height: 29)
                .background {
                    if administratorEnabled {
                        Capsule().fill(Color.red.opacity(0.25))
                    }
                }
                .workspaceControlSurface(tint: administratorEnabled ? .red : nil)

                Button("Upload…", systemImage: "arrow.up.document", action: chooseUpload)
                    .workspaceButtonStyle()
                    .disabled(directory == nil || sftpReadIssue != nil || operation != nil)
                Button("Download…", systemImage: "arrow.down.document", action: chooseDownload)
                    .workspaceButtonStyle()
                    .disabled(selection?.kind != .file || sftpReadIssue != nil || operation != nil)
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
            TableColumn("Permissions") { entry in
                if let permissions = entry.permissions {
                    Text(verbatim: permissions.symbolic)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .help(permissions.octal)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .width(min: 82, ideal: 104)
            TableColumn("Owner") { entry in
                if let owner = entry.ownerLabel {
                    Text(verbatim: owner)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(owner)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .width(min: 65, ideal: 100)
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
                Divider()
                Button("Rename…") { beginEdit(.rename, file: item) }
                Button("Delete…", role: .destructive) { pendingDelete = item }
                Divider()
                Button("Copy") { clipboard = (item, false) }
                Button("Cut") { clipboard = (item, true) }
                pasteButton(into: item.kind == .directory ? item.path : directory.path)
                Divider()
                Button("Change Permissions…") { permissionsFile = item }
                Button("Change Owner…") { beginEdit(.owner, file: item) }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.path, forType: .string)
                }
            } else if paths.isEmpty, operation == nil {
                pasteButton(into: directory.path)
            }
        } primaryAction: { paths in
            guard operation == nil, let item = entry(for: paths, in: directory) else { return }
            if item.kind == .directory { browse(item.path) }
        }
    }

    private func pasteButton(into path: String) -> some View {
        Button("Paste") {
            guard let clipboard, let directory else { return }
            run(String(localized: "Pasting remote item…")) { access in
                try await access.shell.paste(clipboard.file, into: path, move: clipboard.move)
                if clipboard.move { self.clipboard = nil }
                try await readDirectory(directory.path, using: access)
            }
        }
        .disabled(clipboard == nil || operation != nil)
    }

    private func beginEdit(_ edit: Edit, file: RemoteFile) {
        editFile = file
        switch edit {
        case .rename: editValue = file.name
        case .owner: editValue = file.ownerLabel ?? ""
        }
        pendingEdit = edit
    }

    private func apply(_ edit: Edit) {
        guard let file = editFile, let directory, edit.accepts(editValue) else { return }
        let value = editValue
        if edit == .rename, value == file.name { return }
        run(String(localized: "Updating remote item…")) { access in
            switch edit {
            case .rename:
                try await access.shell.rename(file, to: value, in: directory.path)
            case .owner:
                try await access.shell.changeOwner(file, to: value)
            }
            try await readDirectory(directory.path, using: access)
        }
    }

    private func applyPermissionChange() {
        guard let change = permissionChange else { return }
        permissionChange = nil
        guard let directory else { return }
        run(String(localized: "Updating remote item…")) { access in
            do {
                try await access.shell.changePermissions(change.file, to: change.permissions,
                                                         recursively: change.recursively)
            } catch {
                if change.recursively, !Task.isCancelled {
                    try? await readDirectory(directory.path, using: access)
                }
                throw error
            }
            try await readDirectory(directory.path, using: access)
        }
    }

    private func delete(_ file: RemoteFile) {
        guard let directory else { return }
        run(String(localized: "Deleting remote item…")) { access in
            try await access.shell.delete(file)
            if clipboard?.file.path == file.path { clipboard = nil }
            try await readDirectory(directory.path, using: access)
        }
    }

    private func enableAdministrator() {
        guard let id = host.sudoPasswordID else { return }
        let shell = RemoteFileShell(host: host, ssh: ssh, administratorPasswordID: id)
        let path = directory?.path ?? address
        run(String(localized: "Verifying sudo password…")) { _ in
            try await shell.verifyAdministrator()
            try Task.checkCancellation()
            administratorEnabled = true
            sftpReadIssue = nil
            directory = nil
            try await readDirectory(path, using: access)
        }
    }

    private func disableAdministrator() {
        let path = directory?.path ?? address
        administratorEnabled = false
        directory = nil
        selectedPath = nil
        if let operation {
            operation.cancel()
            Task {
                await operation.value
                if visible, !administratorEnabled { browse(path) }
            }
        } else {
            browse(path)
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
        run(String(localized: "Reading remote folder…")) { access in
            try await readDirectory(path, using: access)
        }
    }

    private func readDirectory(_ path: String, using access: Access) async throws {
        address = path
        do {
            let result = try await access.client.list(path)
            try Task.checkCancellation()
            show(result)
            sftpReadIssue = nil
        } catch where access.readsSFTP && !Task.isCancelled && !RemoteFileFailure.isPermissionDenied(error) {
            sftpReadIssue = error.localizedDescription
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
        run(String(localized: "Uploading \(file.lastPathComponent)…")) { access in
            try await access.client.upload(file, into: directory.path)
            try await readDirectory(directory.path, using: access)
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
        run(String(localized: "Downloading \(entry.name)…")) { access in
            try await access.client.download(entry, to: url)
        }
    }

    private func run(_ label: String, action: @escaping @MainActor (Access) async throws -> Void) {
        guard operation == nil else { return }
        let access = self.access
        activity = label
        issue = nil
        operation = Task {
            defer { operation = nil }
            do { try await action(access) }
            catch is CancellationError {}
            catch where !Task.isCancelled {
                if (error as? RemoteFileFailure)?.disablesAdministratorMode == true, administratorEnabled {
                    administratorEnabled = false
                    directory = nil
                    selectedPath = nil
                }
                var message = error.localizedDescription
                if !administratorEnabled, RemoteFileFailure.isPermissionDenied(error) {
                    message += "\n\n" + String(localized: "Try enabling Administrator Permissions and retrying.")
                }
                operationFailure = message
            }
            catch {}
        }
    }
}
