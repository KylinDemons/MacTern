import AppKit
import SwiftUI

struct FileSelection: Identifiable {
    let files: [RemoteFile]

    var id: [String] { files.map(\.id) }
    var singleFile: RemoteFile? { files.count == 1 ? files.first : nil }
    var containsDirectory: Bool { files.contains { $0.kind == .directory } }
    var summary: String { singleFile?.name ?? String(localized: "\(files.count) selected") }
}

struct FileWorkspace: View {
    private struct Access {
        let client: any RemoteFileClient
        let shell: RemoteFileShell
        let readsSFTP: Bool
    }

    private struct BatchFailure: LocalizedError {
        let completed: Int
        let total: Int
        let failures: [(file: RemoteFile, error: Error)]

        var errorDescription: String? {
            var lines = [String(localized: "Completed \(completed) of \(total) items.")]
            for failure in failures.prefix(5) {
                lines.append(failure.file.name + " — " + failure.error.localizedDescription)
            }
            if failures.count > 5 {
                lines.append(String(localized: "And \(failures.count - 5) more failed items."))
            }
            return lines.joined(separator: "\n")
        }
    }

    private let host: HostProfile
    private let ssh: OpenSSH
    private let workspace: WorkspaceModel
    private let preferences: AppPreferences
    private let capabilities: SSHHostCapabilities?
    @State private var resolvedProtocol: SSHFileProtocol?
    @Environment(\.colorScheme) private var colorScheme
    @State private var directory: RemoteDirectory?
    @State private var showsHiddenFiles = false
    @State private var sortOrder = [RemoteFileSort(column: .name)]
    @State private var listingID = UUID()
    @State private var sftpLinkTargetKinds: [String: RemoteFile.LinkTargetKind]?
    @State private var address = "."
    @State private var selectedPaths: Set<String> = []
    @State private var issue: String?
    @State private var sftpReadIssue: String?
    @State private var operation: Task<Void, Never>?
    @State private var activity: String?
    @State private var isReadingDirectory = false
    @State private var sudoMode: SSHAdministratorMode?
    @State private var confirmsAdministrator = false
    @State private var visible = false
    @State private var operationFailure: String?
    @State private var clipboard: (files: [RemoteFile], move: Bool)?
    @State private var cutTask: UUID?
    @State private var showsFileTasks = false
    @State private var newItemKind: RemoteCreationKind?
    @State private var newItemName = ""
    @State private var renameFile: RemoteFile?
    @State private var renameValue = ""
    @State private var permissionsSelection: FileSelection?
    @State private var permissionChange: (selection: FileSelection, permissions: RemoteFilePermissions, recursively: Bool)?
    @State private var ownershipSelection: FileSelection?
    @State private var ownershipChange: (selection: FileSelection, ownership: RemoteOwnershipChange, recursively: Bool)?
    @State private var archiveRequest: FileArchiveRequest?
    @State private var archiveChange: (request: FileArchiveRequest, action: FileArchiveAction)?
    @State private var pendingDelete: FileSelection?
    @State private var pendingMove: FileSelection?
    @State private var moveDestination = ""

    init(host: HostProfile, workspace: WorkspaceModel, preferences: AppPreferences,
         capabilities: SSHHostCapabilities?) {
        self.host = host
        self.workspace = workspace
        self.preferences = preferences
        self.capabilities = capabilities
        let ssh = workspace.ssh
        self.ssh = ssh
    }

    private var fileProtocol: SSHFileProtocol { resolvedProtocol ?? host.sshFileProtocol }

    private var supportsUnixFiles: Bool { capabilities?.supportsUnixFiles == true }
    private var supportsArchives: Bool { capabilities?.supportsArchives == true }
    private var isRoot: Bool { capabilities?.isRoot == true }
    private var usesSudo: Bool { !isRoot && sudoMode != nil }
    private var administratorEnabled: Bool { isRoot || usesSudo }

    private func acceptsName(_ name: String) -> Bool {
        RemoteDirectory.acceptsName(name, in: directory?.path ?? "", windows: capabilities?.platform == .windows)
    }

    private var access: Access {
        let shell = RemoteFileShell(host: host, ssh: ssh, administrator: isRoot ? nil : sudoMode, isRoot: isRoot)
        if usesSudo { return Access(client: shell, shell: shell, readsSFTP: false) }
        return access(using: fileProtocol, shell: shell)
    }

    private func access(using fileProtocol: SSHFileProtocol, shell: RemoteFileShell) -> Access {
        switch fileProtocol {
        case .sftp:
            Access(client: SFTPClient(host: host, ssh: ssh, allowsShellFallback: supportsUnixFiles),
                   shell: shell, readsSFTP: true)
        case .scp:
            Access(client: SCPClient(host: host, ssh: ssh), shell: shell, readsSFTP: false)
        }
    }

    private var singleSelection: RemoteFile? {
        guard selectedPaths.count == 1, let path = selectedPaths.first else { return nil }
        return directory?.files.first(where: { $0.path == path })
    }

    private var isConnected: Bool { workspace.sshConnection(for: host).isConnected }

    var body: some View {
        Group {
            if isConnected {
                browser
            } else {
                VStack(spacing: 0) {
                    ContentUnavailableView {
                        Label("Files", systemImage: WorkspaceSection.files.icon)
                    } description: {
                        Text("Manage host files")
                    } actions: {
                        Button("Connect") { workspace.connectSSH(for: host) }
                            .workspaceButtonStyle(prominent: true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    HStack {
                        fileTasksButton
                        Spacer()
                    }
                    .padding(.horizontal, 15)
                    .frame(height: 38)
                }
            }
        }
        .onAppear {
            visible = true
            if isConnected, directory == nil, operation == nil {
                let rememberedPath = preferences.lastFilePath(for: host.id)
                browse(rememberedPath ?? address, fallsBackToHome: rememberedPath != nil)
            }
        }
        .onChange(of: preferences.remembersLastFilePath) { _, remembersPath in
            if remembersPath, let directory { preferences.rememberFilePath(directory.path, for: host.id) }
        }
        .onDisappear {
            visible = false
            sudoMode = nil
            operation?.cancel()
        }
        .task(id: supportsUnixFiles) {
            guard isConnected, supportsUnixFiles else { return }
            let shell = RemoteFileShell(host: host, ssh: ssh)
            while !Task.isCancelled {
                if await workspace.fileTasks.poll(using: shell), !Task.isCancelled {
                    refreshWhenIdle(address)
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var browser: some View {
        let sort = sortOrder.first ?? RemoteFileSort(column: .name)
        let files = directory?.files(sortedBy: sort, includingHidden: showsHiddenFiles) ?? []
        return VStack(spacing: 0) {
            fileToolbar(visibleCount: files.count)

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

            ZStack {
                directoryContents(files)
                    .opacity(isReadingDirectory ? 0 : 1)
                    .accessibilityHidden(isReadingDirectory)
                    .allowsHitTesting(!isReadingDirectory)
                if isReadingDirectory { directoryLoadingCard }
            }

            HStack(spacing: 8) {
                fileTasksButton
                Spacer()
                creationButtons
                hiddenFilesToggle
                if isRoot || supportsUnixFiles || capabilities?.supportsSudo == true { administratorToggle }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 15)
            .frame(height: 38)
        }
        .sheet(item: $permissionsSelection, onDismiss: applyPermissionChange) { selection in
            FilePermissionsEditor(selection: selection) { permissions, recursively in
                permissionChange = (selection, permissions, recursively)
            }
        }
        .sheet(item: $ownershipSelection, onDismiss: applyOwnershipChange) { selection in
            FileOwnershipEditor(selection: selection, shell: RemoteFileShell(host: host, ssh: ssh),
                                administratorEnabled: administratorEnabled) { ownership, recursively in
                ownershipChange = (selection, ownership, recursively)
            }
        }
        .sheet(item: $archiveRequest, onDismiss: applyArchiveChange) { request in
            FileArchiveEditor(request: request) { action in
                archiveChange = (request, action)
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
                .disabled(!acceptsName(newItemName))
        }
        .alert("Rename", isPresented: Binding(
            get: { renameFile != nil },
            set: { if !$0 { renameFile = nil } }
        ), presenting: renameFile) { file in
            TextField("Name", text: $renameValue)
            Button("Cancel", role: .cancel) {}
            Button("Apply") { rename(file) }
                .disabled(!acceptsName(renameValue))
        } message: { file in
            Text(verbatim: file.name)
        }
        .alert(pendingDelete?.singleFile == nil ? String(localized: "Delete Remote Items?")
               : String(localized: "Delete Remote Item?"), isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { selection in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { delete(selection) }
        } message: { selection in
            if let file = selection.singleFile {
                Text("Permanently delete “\(file.name)” and any contents from the remote host?")
            } else {
                Text("Permanently delete \(selection.files.count) selected items and their contents from the remote host?")
            }
        }
        .alert("Move Remote Items", isPresented: Binding(
            get: { pendingMove != nil },
            set: { if !$0 { pendingMove = nil } }
        ), presenting: pendingMove) { selection in
            TextField("Destination Folder", text: $moveDestination)
            Button("Cancel", role: .cancel) {}
            Button("Move") { move(selection, to: moveDestination) }
                .disabled(!RemoteFileShell.isValidAbsoluteDirectory(moveDestination) || moveDestination == directory?.path)
        } message: { selection in
            Text(selection.summary + "\n" + String(localized: "Enter the absolute path of an existing folder on the remote host."))
        }
    }

    @ViewBuilder private func directoryContents(_ files: [RemoteFile]) -> some View {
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
                Text(sftpReadIssue).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .help(sftpReadIssue)
        } else if let directory, !files.isEmpty {
            fileTable(files, in: directory)
        } else {
            ContentUnavailableView {
                if directory?.files.isEmpty == false {
                    Label("No Visible Items", systemImage: "folder")
                } else if directory != nil {
                    Label("Empty Folder", systemImage: "folder")
                } else {
                    Label("Files", systemImage: "folder")
                }
            } description: {
                if directory?.files.isEmpty == false {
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
    }

    private var directoryLoadingCard: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
                .accessibilityHidden(true)
            Text("Reading remote folder…")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Button("Cancel") { operation?.cancel() }
                .workspaceButtonStyle()
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .workspaceCard()
        .frame(maxWidth: 320)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fileTasksButton: some View {
        let tasks = workspace.fileTasks.tasks(for: host)
        let active = tasks.count(where: \.isActive) + (activity == nil ? 0 : 1)
        let isWorking = isConnected && (activity != nil || tasks.contains {
            ($0.isActive && !$0.waitingForSSH) || ($0.phase == .discarding && $0.detail.isEmpty)
        })
        return Button {
            showsFileTasks.toggle()
        } label: {
            HStack(spacing: 5) {
                Label("File Tasks", systemImage: "list.bullet.rectangle")
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
                if active > 0 {
                    Text(active, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .workspaceButtonStyle()
        .controlSize(.small)
        .popover(isPresented: $showsFileTasks, arrowEdge: .bottom) {
            FileTasksPopover(tasks: workspace.fileTasks.tasks(for: host), isConnected: isConnected,
                             activity: activity, cancelActivity: { operation?.cancel() }) { id in
                workspace.fileTasks.pause(id)
            } resume: { id in
                let folder = address
                workspace.fileTasks.resume(id, using: access.shell) { completed in
                    if !completed.isEmpty { refreshWhenIdle(folder) }
                }
            } cancel: { id in
                workspace.fileTasks.cancel(id, using: access.shell)
            }
        }
    }

    @ViewBuilder private func itemCount(visibleCount: Int) -> some View {
        if !isReadingDirectory {
            if directory != nil, sftpReadIssue == nil {
                if selectedPaths.isEmpty {
                    Text("\(visibleCount) items")
                } else {
                    Text("\(selectedPaths.count) selected")
                }
            } else {
                Text(verbatim: fileProtocol.title)
            }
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
                if !showsHiddenFiles, let directory {
                    selectedPaths.subtract(directory.files.lazy.filter(\.isHidden).map(\.id))
                }
            }
    }

    private var administratorToggle: some View {
        HStack {
            Toggle("Administrator Permissions", isOn: Binding(
                get: { administratorEnabled },
                set: { enabled in
                    guard !isRoot else { return }
                    if enabled, capabilities?.supportsSudo == false {
                        operationFailure = SSHAdministratorFailure.sudoMissing.localizedDescription
                    } else if enabled {
                        confirmsAdministrator = true
                    } else {
                        disableAdministrator()
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(isRoot ? .gray : .red)
            .disabled(isRoot || (operation != nil && !usesSudo))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .workspaceControlSurface(interactive: !isRoot)
        .help(isRoot
              ? Text("This SSH session is already running as root.")
              : Text("Operate on remote files as an administrator."))
    }

    private func fileToolbar(visibleCount: Int) -> some View {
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

                    itemCount(visibleCount: visibleCount)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()

                    Button("Refresh", systemImage: "arrow.clockwise") { browse(address) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(operation != nil)
                }
                .padding(.horizontal, 10)
                .frame(height: 29)
                .background {
                    if usesSudo {
                        Capsule().fill(Color.red.opacity(0.25))
                    }
                }
                .workspaceControlSurface(tint: usesSudo ? .red : nil)

                Group {
                    if supportsArchives {
                        Menu {
                            Button("Upload…") { chooseUpload() }
                            Button("Upload Folder as TAR…") { chooseUpload(packing: .tar) }
                            Button("Upload Folder as TAR.GZ…") { chooseUpload(packing: .gzip) }
                        } label: {
                            Label("Upload…", systemImage: "arrow.up.document")
                        } primaryAction: {
                            chooseUpload()
                        }
                    } else {
                        Button("Upload…", systemImage: "arrow.up.document") { chooseUpload() }
                    }
                }
                    .workspaceButtonStyle()
                    .disabled(directory == nil || sftpReadIssue != nil || operation != nil)
                Button("Download…", systemImage: "arrow.down.document", action: chooseDownload)
                    .workspaceButtonStyle()
                    .disabled(!canDownload || sftpReadIssue != nil || operation != nil)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func fileTable(_ files: [RemoteFile], in directory: RemoteDirectory) -> some View {
        let linkLookupID = preferences.fileIconStyle == .atom && access.readsSFTP ? listingID : nil
        let linkTargetKinds = sftpLinkTargetKinds
        return Table(files, selection: $selectedPaths, sortOrder: $sortOrder) {
            TableColumn("Name", sortUsing: RemoteFileSort(column: .name)) { entry in
                fileLabel(entry, linkTargetKind: entry.linkTargetKind ?? linkTargetKinds?[entry.path])
                    .lineLimit(1)
                    .help(entry.name)
            }
            TableColumn("Size", sortUsing: RemoteFileSort(column: .size)) { entry in
                if entry.kind == .file, let size = entry.size {
                    Text(verbatim: Self.formattedFileSize(size))
                        .monospacedDigit()
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .width(92)
            TableColumn("Permissions") { entry in
                if capabilities?.platform != .windows, let permissions = entry.permissions {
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
                if capabilities?.platform != .windows, let owner = entry.ownerLabel {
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
        .workspaceScrollContentBackground()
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
            if operation == nil {
                if paths.isEmpty, supportsUnixFiles {
                    pasteButton(into: directory.path)
                } else if !paths.isEmpty {
                    itemMenu(FileSelection(files: files.filter { paths.contains($0.id) }), in: directory.path)
                }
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

    @ViewBuilder private func itemMenu(_ selection: FileSelection, in directoryPath: String) -> some View {
        if !selection.files.isEmpty {
            if let item = selection.singleFile {
                if item.kind == .directory {
                    Button("Open Folder") { browse(item.path) }
                    Button("Download…") { chooseDownload(item) }
                    if supportsArchives {
                        Menu("Download Packed…") {
                            Button("TAR · Extract After Download") { chooseDownload(item, packing: .tar) }
                            Button("TAR.GZ · Extract After Download") { chooseDownload(item, packing: .gzip) }
                            Button("Save as TAR…") { chooseDownload(item, packing: .tar, keepsArchive: true) }
                            Button("Save as TAR.GZ…") { chooseDownload(item, packing: .gzip, keepsArchive: true) }
                        }
                    }
                } else if item.kind == .file {
                    Button("Open in Text Editor") { openEditor(item) }
                    Button("Download…") { chooseDownload(item) }
                }
                Divider()
                Button("Rename…") {
                    renameValue = item.name
                    renameFile = item
                }
            }
            Button("Delete…", role: .destructive) { pendingDelete = selection }
            Divider()
            if supportsUnixFiles {
                Button("Copy") {
                    cutTask = nil
                    clipboard = (selection.files, false)
                }
                Button("Cut") {
                    cutTask = nil
                    clipboard = (selection.files, true)
                }
                Button("Move…") {
                    moveDestination = directoryPath
                    pendingMove = selection
                }
                pasteButton(into: selection.singleFile.flatMap { $0.kind == .directory ? $0.path : nil } ?? directoryPath)
                Divider()
            }
            if supportsArchives, selection.files.allSatisfy({ $0.kind != .other }) {
                Button("Compress…") {
                    archiveRequest = FileArchiveRequest(selection: selection, directory: directoryPath)
                }
                if selection.files.allSatisfy({ RemoteArchive(file: $0) != nil }) {
                    Button("Extract…") {
                        archiveRequest = FileArchiveRequest(selection: selection, directory: directoryPath, isExtracting: true)
                    }
                }
                Divider()
            }
            if supportsUnixFiles {
                Button("Change Permissions…") { permissionsSelection = selection }
                Button("Change Owner…") { ownershipSelection = selection }
            }
            Button(selection.singleFile == nil ? "Copy Paths" : "Copy Path") { copyPaths(selection) }
        }
    }

    private func copyPaths(_ selection: FileSelection) {
        var paths = selection.files.map(\.path)
        if paths.count > 1, paths.contains(where: { $0.utf8.contains(10) || $0.utf8.contains(13) }) {
            paths = paths.map {
                $0.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\r", with: "\\r")
                    .replacingOccurrences(of: "\n", with: "\\n")
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    private func pasteButton(into path: String) -> some View {
        Button("Paste") {
            guard let clipboard else { return }
            let task = transfer(clipboard.files, to: path, move: clipboard.move)
            if clipboard.move { cutTask = task }
        }
        .disabled(clipboard == nil || cutTask != nil || operation != nil)
    }

    private func rename(_ file: RemoteFile) {
        let value = renameValue
        guard let directory, acceptsName(value), value != file.name else { return }
        run(String(localized: "Updating remote item…")) { access in
            if supportsUnixFiles {
                try await access.shell.rename(file, to: value, in: directory.path)
            } else if let sftp = access.client as? SFTPClient {
                try await sftp.rename(file, to: value, in: directory.path)
            }
            try await readDirectory(directory.path, using: access)
        }
    }

    private func createItem(_ kind: RemoteCreationKind) {
        let name = newItemName
        guard isConnected, let directory, sftpReadIssue == nil, acceptsName(name) else { return }
        run(String(localized: "Creating “\(name)”…")) { access in
            try await access.client.create(kind, named: name, in: directory.path)
            try await readDirectory(directory.path, using: access)
        }
    }

    private func applyPermissionChange() {
        guard let change = permissionChange else { return }
        permissionChange = nil
        runBatch(String(localized: "Updating remote item…"), files: change.selection.files) { file, shell in
            try await shell.changePermissions(file, to: change.permissions,
                                              recursively: change.recursively && file.kind == .directory)
        }
    }

    private func applyOwnershipChange() {
        guard let change = ownershipChange else { return }
        ownershipChange = nil
        runBatch(String(localized: "Updating remote item…"), files: change.selection.files) { file, shell in
            try await shell.changeOwnership(file, to: change.ownership,
                                            recursively: change.recursively && file.kind == .directory)
        }
    }

    private func applyArchiveChange() {
        guard let change = archiveChange else { return }
        archiveChange = nil
        guard isConnected else { return }
        let files = change.request.selection.files
        let shell = access.shell
        do {
            let plan: RemoteFileTaskPlan
            switch change.action {
            case .compress(let encoding, let name, let path):
                plan = try shell.compressionTask(files, encoding: encoding, named: name, in: path)
            case .extract(let path, let folder, let conflict, let preservesDates):
                plan = try shell.extractionTask(files, in: path, folder: folder.name,
                                                conflict: conflict, preservesDates: preservesDates)
            }
            workspace.fileTasks.start(plan, using: shell) { _ in }
        } catch {
            operationFailure = error.localizedDescription
        }
    }

    private func move(_ selection: FileSelection, to path: String) {
        _ = transfer(selection.files, to: path, move: true)
    }

    private func transfer(_ files: [RemoteFile], to path: String, move: Bool) -> UUID? {
        guard isConnected, !files.isEmpty else { return nil }
        let shell = access.shell
        do {
            let plan = try shell.transferTask(files, into: path, move: move)
            return workspace.fileTasks.start(plan, using: shell) { completed in
                if move {
                    let ids = Set(completed.compactMap { index in
                        index > 0 && index <= files.count ? files[index - 1].id : nil
                    })
                    removeFromClipboard(ids)
                }
                if let cutTask, workspace.fileTasks.tasks(for: host).allSatisfy({ $0.id != cutTask || !$0.isActive }) {
                    self.cutTask = nil
                }
            }
        } catch {
            operationFailure = error.localizedDescription
            return nil
        }
    }

    private func delete(_ selection: FileSelection) {
        guard let directory, isConnected, !selection.files.isEmpty else { return }
        run(String(localized: "Deleting remote item…")) { access in
            defer {
                if Task.isCancelled { refreshWhenIdle(directory.path) }
            }
            let result: (removed: Set<String>, errors: [Error])
            if supportsUnixFiles {
                result = try await access.shell.delete(selection.files, in: directory.path)
            } else if let sftp = access.client as? SFTPClient {
                result = try await sftp.delete(selection.files, in: directory.path)
            } else { return }
            removeFromClipboard(result.removed)
            guard let firstError = result.errors.first else {
                try await readDirectory(directory.path, using: access)
                return
            }
            try? await readDirectory(directory.path, using: access)
            if selection.singleFile != nil { throw firstError }
            let summary = String(localized: "Completed \(result.removed.count) of \(selection.files.count) items.")
            let message = ([summary] + result.errors.prefix(5).map(\.localizedDescription)).joined(separator: "\n")
            if result.errors.contains(where: RemoteFileFailure.isPermissionDenied) {
                throw RemoteFileFailure.permissionDenied(message)
            }
            throw MacTernError(message: message)
        }
    }

    private func removeFromClipboard(_ ids: Set<String>) {
        guard let clipboard else { return }
        let remaining = clipboard.files.filter { !ids.contains($0.id) }
        self.clipboard = remaining.isEmpty ? nil : (remaining, clipboard.move)
    }

    private func runBatch(_ label: String, files: [RemoteFile],
                          action: @escaping @MainActor (RemoteFile, RemoteFileShell) async throws -> Void) {
        guard let directory, isConnected, !files.isEmpty else { return }
        run(label) { access in
            var completed = 0
            var failures: [(file: RemoteFile, error: Error)] = []
            defer {
                if Task.isCancelled { refreshWhenIdle(directory.path) }
            }
            for (index, file) in files.enumerated() {
                try Task.checkCancellation()
                if files.count > 1 { activity = label + " \(index + 1)/\(files.count)" }
                do {
                    try await action(file, access.shell)
                    completed += 1
                } catch {
                    try Task.checkCancellation()
                    if error is SSHAdministratorFailure { throw error }
                    failures.append((file, error))
                }
            }
            if let failure = failures.first {
                try? await readDirectory(directory.path, using: access)
                if files.count == 1 { throw failure.error }
                throw BatchFailure(completed: completed, total: files.count, failures: failures)
            }
            try await readDirectory(directory.path, using: access)
        }
    }

    private func enableAdministrator() {
        guard !isRoot else { return }
        let shell = SSHRemoteShell(host: host, ssh: ssh)
        let path = directory?.path ?? address
        run(String(localized: "Checking administrator permissions…")) { _ in
            let mode = try await shell.verifyAdministrator()
            try Task.checkCancellation()
            sudoMode = mode
            sftpReadIssue = nil
            directory = nil
            try await readDirectory(path, using: access)
        }
    }

    private func disableAdministrator() {
        let path = directory?.path ?? address
        sudoMode = nil
        directory = nil
        selectedPaths.removeAll()
        if let operation {
            operation.cancel()
            Task {
                await operation.value
                if visible, !usesSudo { browse(path) }
            }
        } else {
            browse(path)
        }
    }

    static func formattedFileSize(_ bytes: UInt64) -> String {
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
        if preferences.fileIconStyle == .atom,
           let icon = AtomFileIcons.shared?.icon(for: entry, linkTargetKind: linkTargetKind) {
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

    private func browse(_ path: String, fallsBackToHome: Bool = false) {
        var path = path
        if capabilities?.platform == .windows {
            path = path.replacingOccurrences(of: "\\", with: "/")
            if let colon = path.firstIndex(of: ":"), path.distance(from: path.startIndex, to: colon) == 1 {
                path = "/" + path
            }
        }
        guard !path.isEmpty, !path.contains("\u{0}"), path.utf8.count <= 4096 else {
            issue = String(localized: "Enter a valid remote folder path.")
            return
        }
        run { access in
            let connection = workspace.sshConnection(for: host)
            var directoryAccess = access
            if resolvedProtocol == nil, !usesSudo, host.sshFileProtocol == .scp {
                let features = await connection.fileFeatures(using: ssh)
                try Task.checkCancellation()
                let selected: SSHFileProtocol = features.contains("scp") ? .scp : .sftp
                resolvedProtocol = selected
                directoryAccess = self.access(using: selected, shell: access.shell)
            }
            do {
                try await readDirectory(path, using: directoryAccess, fallsBackToHome: fallsBackToHome,
                                        allowsProtocolFallback: resolvedProtocol == nil && directoryAccess.readsSFTP)
                if resolvedProtocol == nil, directory != nil, directoryAccess.readsSFTP {
                    resolvedProtocol = .sftp
                }
            } catch let error as SFTPOpenFailure {
                let features = await connection.fileFeatures(using: ssh)
                try Task.checkCancellation()
                guard features.contains("scp") else {
                    sftpReadIssue = error.localizedDescription
                    return
                }
                resolvedProtocol = .scp
                try await readDirectory(path, using: self.access(using: .scp, shell: access.shell),
                                        fallsBackToHome: fallsBackToHome)
            }
        }
    }

    private func readDirectory(_ path: String, using access: Access, openedFromLink: Bool = false,
                               fallsBackToHome: Bool = false, allowsProtocolFallback: Bool = false) async throws {
        let previousPath = directory?.path
        isReadingDirectory = true
        defer { isReadingDirectory = false }
        if !openedFromLink { address = path }
        do {
            let result: RemoteDirectory
            do {
                result = try await access.client.list(path)
            } catch where fallsBackToHome && !Task.isCancelled && !(error is SFTPOpenFailure) {
                address = "."
                result = try await access.client.list(".")
            }
            try Task.checkCancellation()
            if access.readsSFTP { workspace.sshConnection(for: host).recordSFTPListing() }
            show(result)
            sftpReadIssue = nil
        } catch let error as SFTPOpenFailure where allowsProtocolFallback {
            throw error
        } catch where !openedFromLink && access.readsSFTP && !Task.isCancelled && !RemoteFileFailure.isPermissionDenied(error) {
            sftpReadIssue = error.localizedDescription
        } catch {
            if !openedFromLink, let previousPath { address = previousPath }
            throw error
        }
    }

    private func show(_ result: RemoteDirectory) {
        if directory?.path == result.path {
            selectedPaths.formIntersection(result.files.lazy.filter { showsHiddenFiles || !$0.isHidden }.map(\.id))
        } else {
            selectedPaths.removeAll()
        }
        directory = result
        listingID = UUID()
        sftpLinkTargetKinds = nil
        address = result.path
        preferences.rememberFilePath(result.path, for: host.id)
    }

    private func chooseUpload(packing: FileTransferRequest.Packing? = nil) {
        guard let directory else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = packing == nil
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Upload")
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            guard acceptsName(file.lastPathComponent), let entry = try FileTransferDisk.metadata(file),
                  entry.kind == .file || entry.kind == .directory else {
                throw FileTransferFailure.unsupportedItem
            }
            enqueueTransfer(.init(direction: .upload, local: file,
                                  remote: RemoteDirectory.itemPath(file.lastPathComponent, in: directory.path),
                                  isDirectory: entry.kind == .directory, usesSFTP: access.readsSFTP,
                                  administrator: access.shell.administrator,
                                  packing: packing ?? (entry.kind == .directory && !access.readsSFTP ? .gzip : nil)))
        } catch {
            operationFailure = error.localizedDescription
        }
    }

    private var canDownload: Bool {
        guard let singleSelection else { return false }
        return singleSelection.kind == .file || singleSelection.kind == .directory
    }

    private func chooseDownload() {
        if let singleSelection { chooseDownload(singleSelection) }
    }

    private func chooseDownload(_ entry: RemoteFile, packing: FileTransferRequest.Packing? = nil, keepsArchive: Bool = false) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = keepsArchive ? packing.map { entry.name + "." + $0.suffix } ?? entry.name : entry.name
        panel.prompt = String(localized: "Download")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        enqueueTransfer(.init(direction: .download, local: url, remote: entry.path,
                              isDirectory: entry.kind == .directory, usesSFTP: access.readsSFTP,
                              administrator: access.shell.administrator,
                              packing: packing ?? (entry.kind == .directory && !access.readsSFTP ? .gzip : nil),
                              keepsArchive: keepsArchive))
    }

    private func enqueueTransfer(_ job: FileTransferRequest) {
        guard isConnected else { return }
        let folder = address
        do {
            try workspace.fileTasks.enqueue(job, using: access.shell) { completed in
                if !completed.isEmpty && job.direction == .upload { refreshWhenIdle(folder) }
            }
            showsFileTasks = true
        } catch {
            operationFailure = error.localizedDescription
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

    private func run(_ label: String? = nil, action: @escaping @MainActor (Access) async throws -> Void) {
        guard isConnected, operation == nil else { return }
        let access = self.access
        activity = label
        issue = nil
        operation = Task {
            defer {
                activity = nil
                operation = nil
            }
            do { try await action(access) }
            catch is CancellationError {}
            catch where !Task.isCancelled && isConnected {
                if error is SSHAdministratorFailure, usesSudo {
                    sudoMode = nil
                    directory = nil
                    selectedPaths.removeAll()
                }
                var message = error.localizedDescription
                let permissionDenied = (error as? BatchFailure)?.failures.contains {
                    RemoteFileFailure.isPermissionDenied($0.error)
                } ?? RemoteFileFailure.isPermissionDenied(error)
                if permissionDenied, let current = workspace.sshConnection(for: host).capabilities,
                   !current.isRoot, !usesSudo, current.supportsUnixFiles {
                    message += "\n\n" + current.administratorPermissionHint
                }
                operationFailure = message
            }
            catch {}
        }
    }
}
