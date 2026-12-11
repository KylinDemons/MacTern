import AppKit
import SwiftUI

@MainActor
final class RemoteTextEditorWindows {
    static let shared = RemoteTextEditorWindows()
    private var windows: [Key: RemoteTextEditorWindow] = [:]

    private struct Key: Hashable {
        let host: String
        let path: String
    }

    func focus(_ file: RemoteFile, on host: HostProfile, textOnly: Bool) throws -> Bool {
        let key = Key(host: OpenSSH.profileIdentity(host), path: file.path)
        guard let editor = windows[key] else { return false }
        if textOnly, editor.document.requiresBinaryConfirmation { throw RemoteFileFailure.unsupportedSymbolicLinkTarget }
        editor.show()
        return true
    }

    func open(_ file: RemoteFile, on host: HostProfile, workspace: WorkspaceModel, cache: RemoteTextFileCache,
              document: RemoteTextFile, textOnly: Bool,
              replace: @escaping (URL) async throws -> Void, didSave: @escaping () -> Void) throws {
        guard try !focus(file, on: host, textOnly: textOnly) else { return }
        let key = Key(host: OpenSSH.profileIdentity(host), path: file.path)
        let editor = RemoteTextEditorWindow(file: file, host: host, workspace: workspace, cache: cache,
                                            document: document, replace: replace, didSave: didSave) { [weak self] in
            self?.windows[key] = nil
        }
        windows[key] = editor
        editor.show()
    }

    var needsQuitConfirmation: Bool { windows.values.contains { $0.needsQuitConfirmation } }

    func closeForQuit() async -> Bool {
        for editor in Array(windows.values) {
            guard await editor.closeForQuit() else { return false }
        }
        return true
    }
}

@MainActor @Observable
final class RemoteTextEditorWindow: NSObject, NSWindowDelegate {
    let file: RemoteFile
    let host: HostProfile
    let document: RemoteTextFile
    let syntax: TextEditorSyntax
    private let cache: RemoteTextFileCache
    private weak var workspace: WorkspaceModel?
    private let replace: (URL) async throws -> Void
    private let didSave: () -> Void
    private let didClose: () -> Void
    private let window: EditorWindow
    @ObservationIgnored weak var textView: NSTextView?
    private var savedText: String
    private var format: RemoteTextFile.Format
    private(set) var isModified = false
    private(set) var isSaving = false
    private var handlingAction = false
    private var closed = false

    var needsQuitConfirmation: Bool { !closed && (isModified || handlingAction) }
    var appAccentColor: AppAccentColor { workspace?.appAccentColor ?? .system }

    init(file: RemoteFile, host: HostProfile, workspace: WorkspaceModel, cache: RemoteTextFileCache, document: RemoteTextFile,
         replace: @escaping (URL) async throws -> Void, didSave: @escaping () -> Void, didClose: @escaping () -> Void) {
        self.file = file
        self.host = host
        self.workspace = workspace
        self.cache = cache
        self.document = document
        self.replace = replace
        self.didSave = didSave
        self.didClose = didClose
        syntax = document.requiresBinaryConfirmation || document.size > RemoteTextFile.warningSize
            ? .plain : TextEditorSyntax(fileName: file.name, text: document.text)
        savedText = document.text
        format = document.format
        window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 610),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init()
        window.title = file.name
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 475, height: 310)
        window.delegate = self
        window.contentView = NSHostingView(rootView: RemoteTextEditorView(editor: self))
        window.save = { [weak self] local in self?.saveFromToolbar(locally: local) }
        window.center()
    }

    func show() {
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
    }

    func textDidChange() {
        guard let textView else { return }
        isModified = !textView.string.utf8.elementsEqual(savedText.utf8)
        window.isDocumentEdited = isModified
    }

    func saveFromToolbar(locally: Bool) {
        guard !handlingAction, locally || !document.isPreview else { return }
        handlingAction = true
        Task {
            defer { handlingAction = false }
            if locally {
                _ = await saveLocal()
            } else {
                _ = await saveRemote()
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !handlingAction else { return false }
        guard isModified else { return true }
        Task { _ = await closeForQuit() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        window.contentView = nil
        didClose()
    }

    func closeForQuit() async -> Bool {
        if closed { return true }
        guard !handlingAction else {
            show()
            return false
        }
        handlingAction = true
        defer { handlingAction = false }
        if isModified {
            show()
            guard await resolveClose() else { return false }
        }
        window.close()
        return true
    }

    private func resolveClose() async -> Bool {
        while true {
            let response = await Self.alert(on: window, title: String(localized: "Save changes before closing?"),
                                            detail: String(localized: "Choose where to save “\(file.name)”."),
                                            buttons: [String(localized: "Save to Remote"), String(localized: "Save to Mac…"),
                                                      String(localized: "Discard Changes"), String(localized: "Cancel")],
                                            destructiveButtonIndex: 2)
            switch response {
            case .alertFirstButtonReturn:
                if await saveRemote(), !isModified { return true }
            case .alertSecondButtonReturn: return await saveLocal()
            case .alertThirdButtonReturn: return true
            default: return false
            }
        }
    }

    private func saveRemote() async -> Bool {
        isSaving = true
        defer { isSaving = false }
        var snapshot: Snapshot?
        var asAdministrator = false
        while true {
            do {
                let pending: Snapshot
                if let snapshot {
                    pending = snapshot
                } else {
                    pending = try await prepareSave()
                    snapshot = pending
                }
                try await writeRemote(pending.url, asAdministrator: asAdministrator)
                markSaved(pending)
                didSave()
                return true
            } catch is CancellationError {
                return false
            } catch {
                switch await remoteSaveFailure(error) {
                case .alertSecondButtonReturn: continue
                case .alertThirdButtonReturn: asAdministrator = true
                default: return false
                }
            }
        }
    }

    private func writeRemote(_ local: URL, asAdministrator: Bool) async throws {
        guard let workspace else { throw Disconnected() }
        if !(await workspace.ssh.isConnected(to: host)) {
            guard await restoreConnection(using: workspace) else { throw Disconnected() }
        }
        if asAdministrator {
            guard let profile = currentProfile else { throw Disconnected() }
            let capabilities = workspace.sshConnection(for: profile).capabilities
            if capabilities?.isRoot != true {
                if capabilities?.supportsSudo == false { throw SSHAdministratorFailure.sudoMissing }
                let mode = try await SSHRemoteShell(host: profile, ssh: workspace.ssh).verifyAdministrator()
                let shell = RemoteFileShell(host: profile, ssh: workspace.ssh, administrator: mode)
                try await shell.replaceContents(of: file, from: local)
                return
            }
        }
        try await replace(local)
    }

    private func remoteSaveFailure(_ error: Error) async -> NSApplication.ModalResponse {
        let connected = await workspace?.ssh.isConnected(to: host) ?? false
        let profile = currentProfile
        let capabilities = profile.flatMap { workspace?.sshConnection(for: $0).capabilities }
        let canRetryAsAdministrator = profile != nil && capabilities?.isRoot != true && capabilities?.supportsSudo != false
        var detail: String
        if error is Disconnected {
            detail = String(localized: "The SSH connection could not be restored. Try again or save to your Mac.")
        } else if !connected {
            detail = String(localized: "The SSH connection dropped. Try again or save to your Mac.")
        } else {
            detail = error.localizedDescription + "\n\n" + String(localized: "Try again or save to your Mac.")
        }
        if connected, capabilities?.isRoot != true, capabilities?.supportsSudo == false,
           RemoteFileFailure.isPermissionDenied(error) {
            detail += "\n\n" + SSHAdministratorFailure.sudoMissing.localizedDescription
        }
        return await Self.alert(on: window, title: String(localized: "Could not save to the remote host"), detail: detail,
                                buttons: [String(localized: "OK"), String(localized: "Retry"),
                                          String(localized: "Retry as Administrator")],
                                disabledButtonIndex: canRetryAsAdministrator ? nil : 2)
    }

    private struct Disconnected: Error {}

    private var currentProfile: HostProfile? {
        guard let workspace else { return nil }
        guard let current = workspace.store.profiles.first(where: { $0.id == host.id })?
            .resolvingJumpProfiles(in: workspace.store.profiles),
              OpenSSH.profileIdentity(current) == OpenSSH.profileIdentity(host) else { return nil }
        return current
    }

    private func restoreConnection(using workspace: WorkspaceModel) async -> Bool {
        guard let current = currentProfile else { return false }
        let connection = workspace.sshConnection(for: current)
        if connection.status == .running {
            await connection.waitForCurrentAttempt()
            return connection.isConnected
        }
        connection.connect(using: workspace)
        let progress = NSHostingController(rootView:
            SSHConnectionDetails(connection: connection, dismissOnSuccess: false)
                .appAccentColor(workspace.appAccentColor)
        )
        let sheet = NSWindow(contentViewController: progress)
        sheet.styleMask = [.titled]
        return await withCheckedContinuation { continuation in
            window.beginSheet(sheet) { _ in continuation.resume(returning: connection.isConnected) }
            Task {
                await connection.waitForCurrentAttempt()
                window.endSheet(sheet)
            }
        }
    }

    private func saveLocal() async -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        panel.prompt = String(localized: "Save to Mac")
        guard await panel.beginSheetModal(for: window) == .OK, let destination = panel.url else { return false }
        isSaving = true
        defer { isSaving = false }
        do {
            let snapshot = try await prepareSave()
            let cache = cache
            try await Task.detached { try cache.export(snapshot.url, to: destination) }.value
            markSaved(snapshot)
            return true
        } catch is CancellationError {
            return false
        } catch {
            await Self.alert(on: window, title: String(localized: "Could not save to your Mac"), detail: error.localizedDescription)
            return false
        }
    }

    private struct Snapshot: Sendable {
        let url: URL
        let format: RemoteTextFile.Format
        let text: String
    }

    private func markSaved(_ snapshot: Snapshot) {
        format = snapshot.format
        savedText = snapshot.text
        textDidChange()
    }

    private func prepareSave() async throws -> Snapshot {
        let text = textView?.string ?? savedText
        if document.isPreview || text.utf8.elementsEqual(document.text.utf8) {
            return Snapshot(url: cache.original, format: document.format, text: text)
        }
        var outputFormat = format
        let format = format
        var data = await Task.detached { format.encode(text) }.value
        if data == nil {
            let convert = await Self.alert(on: window, title: String(localized: "Save using UTF-8?"),
                                           detail: String(localized: "The original encoding cannot represent some of the edited characters."),
                                           buttons: [String(localized: "Use UTF-8"), String(localized: "Cancel")])
            guard convert == .alertFirstButtonReturn else { throw CancellationError() }
            outputFormat = format.utf8
            let utf8 = outputFormat
            data = await Task.detached { utf8.encode(text) }.value
        }
        guard let data else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        let url = cache.edited
        try await Task.detached { try data.write(to: url, options: .atomic) }.value
        return Snapshot(url: url, format: outputFormat, text: text)
    }

    @discardableResult
    static func alert(on window: NSWindow, title: String, detail: String, buttons: [String] = [String(localized: "OK")],
                      destructiveButtonIndex: Int? = nil, disabledButtonIndex: Int? = nil) async -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        for (index, name) in buttons.enumerated() {
            let button = alert.addButton(withTitle: name)
            if name == String(localized: "Cancel") { button.keyEquivalent = "\u{1b}" }
            if index == destructiveButtonIndex { button.hasDestructiveAction = true }
            if index == disabledButtonIndex { button.isEnabled = false }
        }
        return await alert.beginSheetModal(for: window)
    }

    private final class EditorWindow: NSWindow {
        var save: ((Bool) -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if (flags == .command || flags == [.command, .shift]), event.charactersIgnoringModifiers?.lowercased() == "s" {
                save?(flags.contains(.shift))
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }
}

private struct RemoteTextEditorView: View {
    let editor: RemoteTextEditorWindow

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: editor.file.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text(verbatim: "\(editor.host.name) · \(editor.file.path)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if editor.isSaving { ProgressView().controlSize(.small).accessibilityLabel("Saving…") }
                WorkspaceControlGroup {
                    HStack(spacing: 12) {
                        saveButton("Save to Remote", icon: "arrow.up.document") { editor.saveFromToolbar(locally: false) }
                            .disabled(editor.document.isPreview)
                        saveButton("Save to Mac…", icon: "arrow.down.document") { editor.saveFromToolbar(locally: true) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if editor.document.isPreview {
                notice("This file exceeds 20 MiB. The editor shows a read-only preview of the first 2 MiB.")
            } else if editor.document.requiresBinaryConfirmation {
                notice("This file was opened as text. Saving edits may change the original byte representation.")
            }
            Divider()
            CodeTextView(editor: editor)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .appAccentColor(editor.appAccentColor)
    }

    private func saveButton(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: icon, action: action)
            .labelStyle(.iconOnly)
            .workspaceButtonStyle()
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .help(Text(title))
            .accessibilityLabel(Text(title))
            .disabled(editor.isSaving)
    }

    private func notice(_ title: LocalizedStringKey) -> some View {
        Label(title, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 9)
    }
}
