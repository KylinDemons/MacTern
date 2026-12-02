import AppKit
import SwiftUI

struct FileWorkspace: View {
    private struct Access {
        let client: any RemoteFileClient
        let shell: RemoteFileShell
        let readsSFTP: Bool
    }

    private let host: HostProfile
    private let ssh: OpenSSH
    private let workspace: WorkspaceModel
    private let fileProtocol: SSHFileProtocol
    private let client: any RemoteFileClient
    private let iconStyle: FileIconStyle
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var directory: RemoteDirectory?
    @State private var showsHiddenFiles = false
    @State private var sortOrder = [RemoteFileSort(column: .name)]
    @State private var listingID = UUID()
    @State private var sftpLinkTargetKinds: [String: RemoteFile.LinkTargetKind]?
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
    @State private var newItemKind: RemoteCreationKind?
    @State private var newItemName = ""
    @State private var renameFile: RemoteFile?
    @State private var renameValue = ""
    @State private var permissionsFile: RemoteFile?
    @State private var permissionChange: (file: RemoteFile, permissions: RemoteFilePermissions, recursively: Bool)?
    @State private var ownershipFile: RemoteFile?
    @State private var ownershipChange: (file: RemoteFile, ownership: RemoteOwnershipChange, recursively: Bool)?
    @State private var pendingDelete: RemoteFile?

    init(host: HostProfile, workspace: WorkspaceModel, iconStyle: FileIconStyle) {
        self.host = host
        self.workspace = workspace
        self.iconStyle = iconStyle
        let ssh = workspace.ssh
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

    private var isConnected: Bool { workspace.sshConnection(for: host).isConnected }

    var body: some View {
        Group {
            if isConnected {
                browser
            } else {
                ContentUnavailableView {
                    Label("Files", systemImage: WorkspaceSection.files.icon)
                } description: {
                    Text("Manage host files")
                } actions: {
                    Button("Connect") { workspace.connectSSH(for: host) }
                        .workspaceButtonStyle(prominent: true)
                }
            }
        }
        .onAppear {
            visible = true
            if isConnected, directory == nil, operation == nil { browse(address) }
        }
        .onChange(of: isConnected) { _, connected in
            if connected {
                refreshWhenIdle(address)
            } else {
                administratorEnabled = false
                operation?.cancel()
            }
        }
        .onDisappear {
            visible = false
            administratorEnabled = false
            operation?.cancel()
        }
    }

    private var browser: some View {
        let sort = sortOrder.first ?? RemoteFileSort(column: .name)
        let files = directory?.files(sortedBy: sort, includingHidden: showsHiddenFiles) ?? []
        let hasOnlyHiddenItems = directory?.files.isEmpty == false && files.isEmpty
        return VStack(spacing: 0) {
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
            } else if let directory, !files.isEmpty {
                fileTable(files, in: directory)
            } else {
                ContentUnavailableView {
                    if hasOnlyHiddenItems {
                        Label("No Visible Items", systemImage: "folder")
                    } else if directory != nil {
                        Label("Empty Folder", systemImage: "folder")
                    } else {
                        Label("Files", systemImage: "folder")
                    }
                } description: {
                    if hasOnlyHiddenItems {
                        Text("Turn on Show Hidden Files to view this folder’s contents.")
                    } else if directory != nil {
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
                    Text(activity).lineLimit(1)
                    Button("Cancel") { operation?.cancel() }
                        .workspaceButtonStyle()
                        .controlSize(.small)
                } else {
                    if directory != nil, sftpReadIssue == nil {
                        Text("\(files.count) items")
                    } else {
                        Text(verbatim: fileProtocol.title)
                    }
                }
                Spacer()
                creationButtons
                hiddenFilesToggle
                administratorToggle
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 15)
            .frame(height: 38)
        }
        .sheet(item: $permissionsFile, onDismiss: applyPermissionChange) { file in
            FilePermissionsEditor(file: file) { permissions, recursively in
                permissionChange = (file, permissions, recursively)
            }
        }
        .sheet(item: $ownershipFile, onDismiss: applyOwnershipChange) { file in
            FileOwnershipEditor(file: file, shell: RemoteFileShell(host: host, ssh: ssh),
                                administratorEnabled: administratorEnabled) { ownership, recursively in
                ownershipChange = (file, ownership, recursively)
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
        .alert(newItemKind == .directory ? String(localized: "New Folder") : String(localized: "New File"),
               isPresented: Binding(
                   get: { newItemKind != nil },
                   set: { if !$0 { newItemKind = nil } }
               ), presenting: newItemKind) { kind in
            TextField("Name", text: $newItemName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { createItem(kind) }
                .disabled(!RemoteFileShell.isValidName(newItemName))
        }
        .alert("Rename", isPresented: Binding(
            get: { renameFile != nil },
            set: { if !$0 { renameFile = nil } }
        ), presenting: renameFile) { file in
            TextField("Name", text: $renameValue)
            Button("Cancel", role: .cancel) {}
            Button("Apply") { rename(file) }
                .disabled(!RemoteFileShell.isValidName(renameValue))
        } message: { file in
            Text(verbatim: file.name)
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

    private var creationButtons: some View {
        WorkspaceControlGroup {
            HStack(spacing: 8) {
                Button("New File", systemImage: "doc.badge.plus") { startCreating(.file) }
                Button("New Folder", systemImage: "folder.badge.plus") { startCreating(.directory) }
            }
        }
        .workspaceButtonStyle()
        .controlSize(.small)
        .disabled(directory == nil || sftpReadIssue != nil || operation != nil)
    }

    private func startCreating(_ kind: RemoteCreationKind) {
        newItemName = ""
        newItemKind = kind
    }

    private var hiddenFilesToggle: some View {
        Toggle("Show Hidden Files", isOn: $showsHiddenFiles)
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .workspaceControlSurface(interactive: true)
            .onChange(of: showsHiddenFiles) { _, showsHiddenFiles in
                if !showsHiddenFiles, selection?.isHidden == true { selectedPath = nil }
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

    private func fileTable(_ files: [RemoteFile], in directory: RemoteDirectory) -> some View {
        let linkLookupID = iconStyle == .atom && access.readsSFTP ? listingID : nil
        let linkTargetKinds = sftpLinkTargetKinds
        return Table(files, selection: $selectedPath, sortOrder: $sortOrder) {
            TableColumn("Name", sortUsing: RemoteFileSort(column: .name)) { entry in
                fileLabel(entry, linkTargetKind: entry.linkTargetKind ?? linkTargetKinds?[entry.path])
                    .lineLimit(1)
                    .help(entry.name)
            }
            TableColumn("Size", sortUsing: RemoteFileSort(column: .size)) { entry in
                if entry.kind == .file, let size = entry.size {
                    Text(verbatim: formattedFileSize(size))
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
            TableColumn("Owner", sortUsing: RemoteFileSort(column: .owner, order: .reverse)) { entry in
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
            TableColumn("Modified", sortUsing: RemoteFileSort(column: .modified)) { entry in
                if let modified = entry.modified {
                    Text(modified, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                        .foregroundStyle(.secondary)
                }
            }
            .width(min: 145, ideal: 190)
        }
        .onChange(of: sortOrder) { _, newOrder in
            if let primary = newOrder.first, primary.column == .owner, primary.order != .reverse {
                sortOrder = [RemoteFileSort(column: .owner, order: .reverse)]
            }
        }
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
        .task(id: linkLookupID) {
            guard let linkLookupID, sftpLinkTargetKinds == nil else { return }
            let paths = directory.files.filter { $0.kind == .symbolicLink }.map(\.path)
            guard !paths.isEmpty else { return }
            let sftp = SFTPClient(host: host, ssh: ssh)
            if let kinds = try? await sftp.linkTargetKinds(paths), !Task.isCancelled, listingID == linkLookupID {
                sftpLinkTargetKinds = kinds
            }
        }
        .contextMenu(forSelectionType: String.self) { paths in
            if operation == nil, let item = entry(for: paths, in: directory) {
                if item.kind == .directory {
                    Button("Open Folder") { browse(item.path) }
                } else if item.kind == .file {
                    Button("Open in Text Editor") { openEditor(item) }
                    Button("Download…") { chooseDownload(item) }
                }
                Divider()
                Button("Rename…") {
                    renameValue = item.name
                    renameFile = item
                }
                Button("Delete…", role: .destructive) { pendingDelete = item }
                Divider()
                Button("Copy") { clipboard = (item, false) }
                Button("Cut") { clipboard = (item, true) }
                pasteButton(into: item.kind == .directory ? item.path : directory.path)
                Divider()
                Button("Change Permissions…") { permissionsFile = item }
                Button("Change Owner…") { ownershipFile = item }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.path, forType: .string)
                }
            } else if paths.isEmpty, operation == nil {
                pasteButton(into: directory.path)
            }
        } primaryAction: { paths in
            guard operation == nil, let item = entry(for: paths, in: directory) else { return }
            switch item.kind {
            case .directory: browse(item.path)
            case .file: openEditor(item)
            case .symbolicLink: openLink(item)
            case .other: break
            }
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

    private func rename(_ file: RemoteFile) {
        let value = renameValue
        guard let directory, RemoteFileShell.isValidName(value), value != file.name else { return }
        run(String(localized: "Updating remote item…")) { access in
            try await access.shell.rename(file, to: value, in: directory.path)
            try await readDirectory(directory.path, using: access)
        }
    }

    private func createItem(_ kind: RemoteCreationKind) {
        let name = newItemName
        guard isConnected, let directory, sftpReadIssue == nil, RemoteFileShell.isValidName(name) else { return }
        run(String(localized: "Creating “\(name)”…")) { access in
            try await access.client.create(kind, named: name, in: directory.path)
            try await readDirectory(directory.path, using: access)
        }
    }

    private func applyPermissionChange() {
        guard let change = permissionChange else { return }
        permissionChange = nil
        updateAttributes(recursively: change.recursively) { shell in
            try await shell.changePermissions(change.file, to: change.permissions, recursively: change.recursively)
        }
    }

    private func applyOwnershipChange() {
        guard let change = ownershipChange else { return }
        ownershipChange = nil
        updateAttributes(recursively: change.recursively) { shell in
            try await shell.changeOwnership(change.file, to: change.ownership, recursively: change.recursively)
        }
    }

    private func updateAttributes(recursively: Bool, action: @escaping (RemoteFileShell) async throws -> Void) {
        guard let directory else { return }
        run(String(localized: "Updating remote item…")) { access in
            do {
                try await action(access.shell)
            } catch {
                if recursively, !Task.isCancelled {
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

    private func formattedFileSize(_ bytes: UInt64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let number = value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
        return "\(number) \(units[unit])"
    }

    private func entry(for paths: Set<String>, in directory: RemoteDirectory) -> RemoteFile? {
        guard paths.count == 1, let path = paths.first else { return nil }
        return directory.files.first { $0.path == path }
    }

    @ViewBuilder private func fileLabel(_ entry: RemoteFile, linkTargetKind: RemoteFile.LinkTargetKind?) -> some View {
        if iconStyle == .atom, let icon = AtomFileIcons.shared?.icon(for: entry, linkTargetKind: linkTargetKind) {
            Label {
                Text(verbatim: entry.name)
            } icon: {
                Image(nsImage: icon.image)
                    .renderingMode(.template)
                    .foregroundStyle(icon.color(for: colorScheme))
                    .accessibilityHidden(true)
            }
        } else {
            Label(entry.name, systemImage: systemIcon(for: entry.kind))
        }
    }

    private func systemIcon(for kind: RemoteFile.Kind) -> String {
        switch kind {
        case .directory: "folder"
        case .file: "doc"
        case .symbolicLink, .other: "arrow.turn.up.right"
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

    private func readDirectory(_ path: String, using access: Access, openedFromLink: Bool = false) async throws {
        if !openedFromLink { address = path }
        do {
            let result = try await access.client.list(path)
            try Task.checkCancellation()
            show(result)
            sftpReadIssue = nil
        } catch where !openedFromLink && access.readsSFTP && !Task.isCancelled && !RemoteFileFailure.isPermissionDenied(error) {
            sftpReadIssue = error.localizedDescription
        }
    }

    private func show(_ result: RemoteDirectory) {
        directory = result
        listingID = UUID()
        sftpLinkTargetKinds = nil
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

    private func openLink(_ link: RemoteFile) {
        run(String(localized: "Opening \(link.name)…")) { access in
            let target = try await access.client.resolveLink(link)
            try Task.checkCancellation()
            switch target.kind {
            case .directory: try await readDirectory(target.path, using: access, openedFromLink: true)
            case .file: try await openEditor(target, using: access, textOnly: true)
            case .symbolicLink, .other: throw RemoteFileFailure.unsupportedSymbolicLinkTarget
            }
        }
    }

    private func openEditor(_ file: RemoteFile) {
        run(String(localized: "Opening \(file.name)…")) { access in
            try await openEditor(file, using: access)
        }
    }

    private func openEditor(_ file: RemoteFile, using access: Access, textOnly: Bool = false) async throws {
        let editors = RemoteTextEditorWindows.shared
        guard try !editors.focus(file, on: host, textOnly: textOnly), let parent = NSApp.keyWindow else { return }
        let folder = directory?.path
        var confirmedSize = false
        if let size = file.size, size > RemoteTextFile.warningSize {
            guard await confirmEditor(file, size: size, binary: false, on: parent) else { return }
            confirmedSize = true
        }
        try Task.checkCancellation()
        let cache = try RemoteTextFileCache()
        try await access.client.download(file, to: cache.original)
        let document = try await Task.detached(priority: .userInitiated) {
            try RemoteTextFile.load(cache.original)
        }.value
        try Task.checkCancellation()
        if textOnly, document.requiresBinaryConfirmation { throw RemoteFileFailure.unsupportedSymbolicLinkTarget }
        if document.requiresBinaryConfirmation || (!confirmedSize && document.size > RemoteTextFile.warningSize) {
            let size = confirmedSize ? 0 : document.size
            guard await confirmEditor(file, size: size, binary: document.requiresBinaryConfirmation, on: parent) else { return }
        }
        try Task.checkCancellation()
        try editors.open(file, on: host, workspace: workspace, cache: cache, document: document, textOnly: textOnly) { local in
            try await access.client.replaceContents(of: file, from: local)
        } didSave: {
            if let folder { refreshWhenIdle(folder) }
        }
    }

    private func refreshWhenIdle(_ folder: String) {
        Task {
            await operation?.value
            guard visible, isConnected, address == folder else { return }
            browse(folder)
        }
    }

    private func confirmEditor(_ file: RemoteFile, size: UInt64, binary: Bool, on window: NSWindow) async -> Bool {
        let title = binary ? String(localized: "This file does not appear to be text. Open it anyway?")
            : String(localized: "This file is large. Open it anyway?")
        var detail = file.name
        if size > RemoteTextFile.editingLimit {
            detail += "\n\n" + String(localized: "This file exceeds 20 MiB. The editor shows a read-only preview of the first 2 MiB.")
        } else if size > RemoteTextFile.warningSize {
            detail += "\n\n" + String(localized: "Files over 2 MiB may be slow to edit. Syntax highlighting is turned off.")
        }
        if binary {
            detail += "\n\n" + String(localized: "Saving edits as text may change the original bytes.")
        }
        let response = await RemoteTextEditorWindow.alert(on: window, title: title, detail: detail,
                                                          buttons: [String(localized: "Open"), String(localized: "Cancel")])
        return response == .alertFirstButtonReturn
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
