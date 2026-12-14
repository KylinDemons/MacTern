import AppKit
import SwiftUI

struct TerminalWorkbench: View {
    private struct PaneDrop {
        let destination: UUID
        let position: TerminalWorkbenchLayout.Position
    }

    let workspace: WorkspaceModel
    let model: TerminalWorkbenchModel
    let close: (TerminalSession) -> Void
    let detach: (TerminalSession) -> Void
    var switchToSeparateWindow: (() -> Void)? = nil
    var showMainWindow: (() -> Void)? = nil

    @Environment(\.appAccentColor) private var accentColor
    @FocusState private var composerFocused: Bool
    @State private var showsAddTerminals = false
    @State private var terminalChoices: [WorkbenchTerminalChoice] = []
    @State private var upload: WorkbenchUpload?
    @State private var transferHost: HostProfile?
    @State private var isPreparingUpload = false
    @State private var status: String?
    @GestureState private var paneDrop: PaneDrop?

    private var targets: [TerminalSession] { workspace.workbenchTargets(in: model) }

    private var panes: [TerminalSession] {
        let byID = Dictionary(uniqueKeysWithValues: workspace.sessions.map { ($0.id, $0) })
        return (model.layout?.terminals ?? []).compactMap { byID[$0] }
    }

    var body: some View {
        VStack(spacing: 9) {
            if let layout = model.layout {
                toolbar
                tiles(layout)
                if model.showsComposer { composer }
            } else {
                emptyWorkbench
            }
            if let status {
                HStack {
                    Text(status)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { self.status = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding([.horizontal, .bottom], 14)
        .padding(.top, 5)
        .sheet(isPresented: $showsAddTerminals, onDismiss: addSelectedTerminals) {
            WorkbenchTerminalPicker(sessions: sessionOptions, newTerminals: newTerminalOptions) { choices in
                terminalChoices = choices
                showsAddTerminals = false
            }
        }
        .sheet(item: $upload) { request in
            WorkbenchUploadSheet(request: request) { path in
                isPreparingUpload = true
                Task { await enqueue(request, in: path) }
            }
        }
    }

    private var emptyWorkbench: some View {
        let taskHosts = uploadTaskHosts
        return ContentUnavailableView {
            Label("Terminal Workbench", systemImage: "rectangle.split.2x2")
        } description: {
            Text("Add open sessions or start new terminals to arrange them side by side.")
        } actions: {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Button("New Local Terminal") { workspace.openWorkbenchTerminal(for: .local, in: model) }
                        .workspaceButtonStyle(prominent: true)
                    addButton
                }
                if !taskHosts.isEmpty {
                    fileTasksMenu(for: taskHosts)
                        .popover(item: $transferHost, content: transferDetails)
                }
            }
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        HStack(spacing: 9) {
            addButton
            Spacer(minLength: 4)
            if let switchToSeparateWindow {
                Button("Switch to Separate Window", systemImage: "macwindow", action: switchToSeparateWindow)
                    .workspaceButtonStyle()
                    .fixedSize()
            }
            Button(model.broadcastsInput ? "Broadcast On" : "Broadcast Keys",
                   systemImage: model.broadcastsInput ? "wave.3.right.circle.fill" : "wave.3.right.circle") {
                model.broadcastsInput.toggle()
            }
            .workspaceButtonStyle(prominent: model.broadcastsInput)
            .disabled(!model.broadcastsInput && targets.isEmpty)
            .help("Send keystrokes and pasted text from a selected pane to all selected terminals.")
            .accessibilityValue(model.broadcastsInput ? Text("On") : Text("Off"))
            Button("Batch Commands", systemImage: "text.alignleft") { model.showsComposer.toggle() }
                .labelStyle(.iconOnly)
                .workspaceButtonStyle()
                .help(model.showsComposer ? "Hide Batch Commands" : "Show Batch Commands")
            actionsMenu
        }
        .controlSize(.small)
        .frame(height: 34)
    }

    private var addButton: some View {
        Button("Add Terminal", systemImage: "plus") {
            showsAddTerminals = true
        }
        .workspaceButtonStyle()
        .fixedSize()
    }

    private var sessionOptions: [WorkbenchTerminalPicker.Option] {
        workspace.availableWorkbenchSessions.map { session in
            .init(id: .session(session.id), title: sessionLabel(session),
                  detail: session.state.isOpen ? session.host.endpoint : session.state.label,
                  icon: session.host.kind.icon)
        }
    }

    private var newTerminalOptions: [WorkbenchTerminalPicker.Option] {
        let activeSerialProfiles = Set(workspace.sessions.compactMap {
            $0.host.kind == .serial && $0.state.isOpen ? $0.host.id : nil
        })
        return ([HostProfile.local] + workspace.store.profiles).filter { !activeSerialProfiles.contains($0.id) }.map { profile in
            .init(id: .newTerminal(profile.id),
                  title: profile.kind == .local ? String(localized: "New Local Terminal") : profile.name,
                  detail: profile.endpoint, icon: profile.kind.icon)
        }
    }

    private func addSelectedTerminals() {
        guard !terminalChoices.isEmpty else { return }
        let choices = terminalChoices
        terminalChoices.removeAll()
        workspace.addWorkbenchTerminals(choices, to: model)
    }

    private var actionsMenu: some View {
        let taskHosts = uploadTaskHosts
        return Menu("Workbench Actions", systemImage: "ellipsis.circle") {
            if let showMainWindow {
                Button("Show Main Window", action: showMainWindow)
                Divider()
            }
            Button("Select All Terminals") { model.selectAll(true) }
            Button("Deselect All Terminals") { model.selectAll(false) }
                .disabled(model.selection.isEmpty)
            Divider()
            Button("Upload Files…", systemImage: "arrow.up.document", action: chooseUpload)
                .disabled(uploadTargets.isEmpty || isPreparingUpload)
            Button("Clear Selected Terminals", systemImage: "eraser") {
                for session in panes where model.selection.contains(session.id) {
                    session.view?.clearDisplay()
                }
            }
            .disabled(model.selection.isEmpty)
            if !taskHosts.isEmpty {
                fileTasksMenu(for: taskHosts)
            }
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .popover(item: $transferHost, content: transferDetails)
    }

    private var uploadTaskHosts: [HostProfile] {
        workspace.store.profiles.filter { $0.kind == .ssh }.map {
            $0.resolvingJumpProfiles(in: workspace.store.profiles)
        }.filter { !uploadTasks(for: $0).isEmpty }
    }

    private func fileTasksMenu(for hosts: [HostProfile]) -> some View {
        Menu("File Tasks") {
            ForEach(hosts) { host in
                Button(host.name) { transferHost = host }
            }
        }
    }

    private func transferDetails(for host: HostProfile) -> some View {
        let connection = workspace.sshConnection(for: host)
        let shell = RemoteFileShell(host: host, ssh: workspace.ssh, isRoot: connection.capabilities?.isRoot == true)
        return VStack(alignment: .trailing, spacing: 0) {
            FileTasksPopover(tasks: uploadTasks(for: host), isConnected: connection.isConnected,
                             activity: nil, cancelActivity: {}, pause: workspace.fileTasks.pause,
                             resume: { id in workspace.fileTasks.resume(id, using: shell) { _ in } },
                             cancel: { id in workspace.fileTasks.cancel(id, using: shell) })
            Button("Open Files") {
                transferHost = nil
                workspace.showHost(host.id, section: .files)
                showMainWindow?()
            }
            .padding([.trailing, .bottom], 16)
        }
    }

    private func tiles(_ layout: TerminalWorkbenchLayout) -> some View {
        GeometryReader { geometry in
            let minimum = layout.minimumSize
            let size = CGSize(width: max(geometry.size.width, minimum.width),
                              height: max(geometry.size.height, minimum.height))
            let arrangement = layout.arrangement(in: size)
            let byID = Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0) })
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    ForEach(arrangement.panes) { placement in
                        if let session = byID[placement.id] {
                            tile(session, arrangement: arrangement)
                                .frame(width: placement.frame.width, height: placement.frame.height)
                                .offset(x: placement.frame.minX, y: placement.frame.minY)
                        }
                    }
                    ForEach(arrangement.dividers) { divider in
                        resizeHandle(divider)
                            .frame(width: divider.frame.width, height: divider.frame.height)
                            .offset(x: divider.frame.minX, y: divider.frame.minY)
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .coordinateSpace(.named("terminalWorkbench"))
            }
            .defaultScrollAnchor(.topLeading)
            .scrollIndicators(.automatic)
        }
    }

    private func tile(_ session: TerminalSession, arrangement: TerminalWorkbenchLayout.Arrangement) -> some View {
        let selected = model.selection.contains(session.id)
        let broadcasting = selected && model.broadcastsInput && session.state == .running
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { model.selection.contains(session.id) },
                                     set: { model.setSelected(session.id, $0) })) {
                    Text("Target \(title(session))")
                }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .help("Include this terminal in batch actions")
                HStack(spacing: 5) {
                    Circle().fill(session.state == .running ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(title(session)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .gesture(moveGesture(for: session.id, in: arrangement))
                .help("Drag to an edge to split or to the center to swap.")
                Button("Detach to New Window", systemImage: "arrow.up.right.square") { detach(session) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .help("Detach to New Window")
                paneMenu(session)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(broadcasting ? accentColor.opacity(0.18) : Color.primary.opacity(0.035))
            TerminalPane(session: session, theme: workspace.terminalTheme,
                         focusesOnMount: showMainWindow != nil && arrangement.panes.first?.id == session.id) {
                workspace.reconnectTerminal(session, showAuthorization: showMainWindow)
            }
        }
        .clipShape(.rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(broadcasting ? accentColor : Color.primary.opacity(0.13), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .overlay {
            if let paneDrop, paneDrop.destination == session.id {
                dropIndicator(at: paneDrop.position)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func moveGesture(for source: UUID, in arrangement: TerminalWorkbenchLayout.Arrangement) -> some Gesture {
        DragGesture(coordinateSpace: .named("terminalWorkbench"))
            .updating($paneDrop) { value, drop, _ in
                drop = destination(at: value.location, excluding: source, in: arrangement)
            }
            .onEnded { value in
                guard let drop = destination(at: value.location, excluding: source, in: arrangement) else { return }
                model.move(source, to: drop.destination, at: drop.position)
            }
    }

    private func destination(at point: CGPoint, excluding source: UUID,
                             in arrangement: TerminalWorkbenchLayout.Arrangement) -> PaneDrop? {
        guard let pane = arrangement.panes.first(where: { $0.id != source && $0.frame.contains(point) }) else { return nil }
        let local = CGPoint(x: point.x - pane.frame.minX, y: point.y - pane.frame.minY)
        return PaneDrop(destination: pane.id, position: .init(at: local, in: pane.frame.size))
    }

    private func dropIndicator(at position: TerminalWorkbenchLayout.Position) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let frame = switch position {
            case .left: CGRect(x: 0, y: 0, width: width / 2, height: height)
            case .right: CGRect(x: width / 2, y: 0, width: width / 2, height: height)
            case .top: CGRect(x: 0, y: 0, width: width, height: height / 2)
            case .bottom: CGRect(x: 0, y: height / 2, width: width, height: height / 2)
            case .center: CGRect(x: 0, y: 0, width: width, height: height)
            }
            RoundedRectangle(cornerRadius: 9)
                .fill(accentColor.opacity(0.19))
                .strokeBorder(accentColor, lineWidth: 2)
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)
        }
    }

    private func paneMenu(_ session: TerminalSession) -> some View {
        Menu("Terminal Actions", systemImage: "ellipsis") {
            Button("Open in Host View") {
                workspace.removeWorkbenchTerminal(session, from: model, opensHostView: true)
            }
            if panes.count > 1 {
                Menu("Move Terminal") {
                    ForEach(panes.filter { $0.id != session.id }) { target in
                        Menu(sessionLabel(target)) {
                            Button("Left") { model.move(session.id, to: target.id, at: .left) }
                            Button("Right") { model.move(session.id, to: target.id, at: .right) }
                            Button("Above") { model.move(session.id, to: target.id, at: .top) }
                            Button("Below") { model.move(session.id, to: target.id, at: .bottom) }
                            Button("Swap Positions") { model.move(session.id, to: target.id, at: .center) }
                        }
                    }
                }
            }
            Button("Remove from Workbench") { workspace.removeWorkbenchTerminal(session, from: model) }
            Button("Close Terminal", role: .destructive) { close(session) }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .labelStyle(.iconOnly)
        .fixedSize()
    }

    private func resizeHandle(_ divider: TerminalWorkbenchLayout.Divider) -> some View {
        let horizontal = divider.axis == .horizontal
        return Color.clear
            .overlay {
                Capsule().fill(.tertiary)
                    .frame(width: horizontal ? 2 : 24, height: horizontal ? 24 : 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("terminalWorkbench"))
                .onChanged { model.resize(divider.id, to: divider.fraction(at: $0.location)) })
            .accessibilityLabel("Resize Split")
            .accessibilityAdjustableAction { direction in
                var center = CGPoint(x: divider.frame.midX, y: divider.frame.midY)
                let step: CGFloat = direction == .increment ? 24 : -24
                if horizontal { center.x += step } else { center.y += step }
                model.resize(divider.id, to: divider.fraction(at: center))
            }
    }

    private var composer: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Batch Commands").font(.subheadline.weight(.semibold))
                Spacer()
                if targets.isEmpty {
                    Text("Select a running terminal")
                } else {
                    Text("Selected running terminals: \(targets.count)")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            TextEditor(text: $model.command)
                .font(.system(.body, design: .monospaced))
                .focused($composerFocused)
                .scrollContentBackground(.hidden)
                .padding(3)
                .frame(height: 66)
                .background(.background, in: .rect(cornerRadius: 6))
                .accessibilityLabel("Batch Command")
            HStack {
                Text("⌘↩ to execute")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Execute", systemImage: "paperplane") {
                    let command = model.command
                    for session in targets { session.view?.submitCommand(command) }
                }
                .keyboardShortcut(composerFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .workspaceButtonStyle(prominent: true)
                .disabled(targets.isEmpty || model.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(9)
        .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 9))
    }

    private func sessionLabel(_ session: TerminalSession) -> String {
        let name = session.host.name
        let title = title(session)
        return name == session.title && title == session.title ? name : "\(name) · \(title)"
    }

    private func title(_ session: TerminalSession) -> String {
        let matches = workspace.terminals(for: session.host).filter { $0.title == session.title }
        guard matches.count > 1, let index = matches.firstIndex(where: { $0.id == session.id }) else {
            return session.title
        }
        return "\(session.title) [\(index + 1)]"
    }

    private func uploadTasks(for host: HostProfile) -> [FileTaskCenter.Record] {
        workspace.fileTasks.tasks(for: host).filter { record in
            guard let transfer = record.work.transfer else { return false }
            return transfer.direction == .upload && transfer.administrator == nil
        }
    }

    private var uploadTargets: [WorkbenchUpload.Target] {
        var identities: Set<String> = []
        return targets.compactMap { session in
            let host = session.host
            guard host.kind == .ssh, identities.insert(OpenSSH.profileIdentity(host)).inserted else { return nil }
            let connection = workspace.sshConnection(for: host)
            guard connection.isConnected, !connection.isDisconnecting, let capabilities = connection.capabilities,
                  let fileProtocol = capabilities.fileProtocol(preferred: host.sshFileProtocol) else { return nil }
            return .init(host: host, capabilities: capabilities, fileProtocol: fileProtocol)
        }
    }

    private func chooseUpload() {
        let targets = uploadTargets
        guard !targets.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        upload = WorkbenchUpload(files: panel.urls, targets: targets)
    }

    private func enqueue(_ request: WorkbenchUpload, in path: String) async {
        var failures: [String] = []
        var queued = 0
        defer {
            upload = nil
            isPreparingUpload = false
            status = String(localized: "Uploads queued: \(queued)")
            if !failures.isEmpty {
                showMainWindow?()
                workspace.problem = failures.joined(separator: "\n")
            }
        }
        let files = request.files.filter { file in
            do {
                guard try FileTransferDisk.metadata(file)?.kind == .file else {
                    throw FileTransferFailure.unsupportedItem
                }
                return true
            } catch {
                failures.append("\(file.lastPathComponent) — \(error.localizedDescription)")
                return false
            }
        }
        guard !files.isEmpty else { return }
        let ssh = workspace.ssh
        await withTaskGroup(of: (WorkbenchUpload.Target, Result<String, Error>).self) { group in
            for target in request.targets {
                group.addTask {
                    do { return (target, .success(try await target.directory(path, using: ssh))) }
                    catch { return (target, .failure(error)) }
                }
            }
            for await (target, result) in group {
                let host = target.host
                do {
                    let folder = try result.get()
                    let connection = workspace.sshConnection(for: host)
                    guard connection.isConnected, !connection.isDisconnecting else {
                        throw MacTernError(message: String(localized: "SSH connection closed."))
                    }
                    let shell = RemoteFileShell(host: host, ssh: ssh, isRoot: target.capabilities.isRoot)
                    for file in files {
                        let name = file.lastPathComponent
                        do {
                            guard RemoteDirectory.acceptsName(name, in: folder, windows: target.capabilities.platform == .windows) else {
                                throw FileTransferFailure.unsupportedItem
                            }
                            let job = FileTransferRequest(direction: .upload, local: file,
                                                          remote: RemoteDirectory.itemPath(name, in: folder),
                                                          isDirectory: false, usesSFTP: target.fileProtocol == .sftp,
                                                          administrator: nil)
                            try workspace.fileTasks.enqueue(job, using: shell) { _ in }
                            queued += 1
                        } catch {
                            failures.append("\(host.name) · \(name) — \(error.localizedDescription)")
                        }
                    }
                } catch {
                    failures.append("\(host.name) — \(error.localizedDescription)")
                }
            }
        }
    }
}
