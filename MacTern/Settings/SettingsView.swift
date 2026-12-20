import AppKit
import SwiftUI

private let settingsSidebarMaximumWidth: CGFloat = 190

@MainActor
final class SettingsWindowReference {
    weak var window: NSWindow?

    func close() {
        guard let window, window.isVisible || window.isMiniaturized else { return }
        window.close()
    }
}

struct SettingsView: View {
    @Bindable var preferences: AppPreferences
    let workspace: WorkspaceModel
    let windowReference: SettingsWindowReference

    @State private var pane: Pane = .general
    @State private var confirmsReopen = false
    @State private var reopening = false
    @State private var reopenError: String?
    @State private var confirmsKeychainDeletion = false
    @State private var securityError: String?
    @State private var keychainCleared = false
    @State private var credentialPrompt: CredentialPasswordSheet.Purpose?
    @State private var confirmsVaultReset = false
    @State private var storageConfirmation: CredentialStorageMode?

    private enum Pane: CaseIterable, Identifiable {
        case general, appearance, terminal, files, utilities, security, systemPermissions, about

        var id: Self { self }

        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .appearance: String(localized: "Appearance")
            case .terminal: String(localized: "Terminal")
            case .files: String(localized: "Files")
            case .utilities: String(localized: "Utilities")
            case .security: String(localized: "Security")
            case .systemPermissions: String(localized: "System Permissions")
            case .about: String(localized: "About")
            }
        }

        var icon: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "circle.lefthalf.filled"
            case .terminal: "terminal"
            case .files: "folder"
            case .utilities: "wrench.and.screwdriver"
            case .security: "lock.shield"
            case .systemPermissions: "checkmark.shield"
            case .about: "info.circle"
            }
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $pane) {
                ForEach(Pane.allCases) { page in
                    Label {
                        Text(page.title)
                    } icon: {
                        SidebarIcon(systemName: page.icon)
                    }
                    .sidebarRowAccent(preferences.accentColor.tint, selected: pane == page)
                    .tag(page)
                }
            }
            .listStyle(.sidebar)
            .sidebarSelectionAppearance(preferences.accentColor.tint)
            .navigationSplitViewColumnWidth(min: 140, ideal: 164, max: settingsSidebarMaximumWidth)
            .toolbar(removing: .sidebarToggle)
            .background { SettingsWindowConfiguration(windowReference: windowReference) }
        } detail: {
            Form {
                switch pane {
                case .general:
                    generalSettings
                case .appearance:
                    Section {
                        AppearancePicker(selection: $preferences.appearance)
                    }
                    Section {
                        AccentColorPicker(selection: $preferences.accentColor)
                    } header: {
                        HStack {
                            Text("Accent Color")
                            Spacer()
                            Text(preferences.accentColor.title)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                case .terminal:
                    TerminalSettings(preferences: preferences)
                case .files:
                    Section {
                        Picker("File Icon Style", selection: $preferences.fileIconStyle) {
                            ForEach(FileIconStyle.allCases) { style in
                                Text(style.title).tag(style)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Section {
                        Toggle("Remember Last Visited Folder", isOn: $preferences.remembersLastFilePath)
                    } footer: {
                        Text("Return to the last folder you opened for each connection.")
                    }
                case .utilities:
                    MACAddressSettings()
                case .security:
                    securitySettings
                case .systemPermissions:
                    SystemPermissionsSettings()
                case .about:
                    AboutSettings()
                }
            }
            .formStyle(.grouped)
            .navigationTitle(pane.title)
            .toolbarTitleDisplayMode(.inline)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 560, minHeight: 240)
        .onAppear(perform: preferences.applyAppearance)
        .alert("Reopen MacTern?", isPresented: $confirmsReopen) {
            Button("Cancel", role: .cancel) {}
            Button("Reopen", action: reopen)
        } message: {
            Text("Reopening MacTern applies the language change and closes active terminal sessions.")
        }
        .alert("Could Not Reopen MacTern", isPresented: Binding(
            get: { reopenError != nil },
            set: { if !$0 { reopenError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reopenError ?? "")
        }
        .alert("Delete MacTern’s Keychain Items?", isPresented: $confirmsKeychainDeletion) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Keychain Items", role: .destructive, action: clearKeychain)
        } message: {
            Text("This permanently deletes the credentials MacTern saved in the system Keychain, including SSH login passwords. Your saved connections and private key files are kept. You may need to enter passwords again.")
        }
        .sheet(item: $credentialPrompt) { purpose in
            CredentialPasswordSheet(purpose: purpose, migrationSource: workspace.store.storageMode) { password in
                switch purpose {
                case .create:
                    try await workspace.store.changeCredentialStorage(to: .encryptedVault, masterPassword: password)
                case .unlock:
                    try await workspace.store.unlockCredentialVault(password: password)
                case .moveToKeychain:
                    try await workspace.store.changeCredentialStorage(to: .keychain, masterPassword: password)
                case .moveToPlaintext:
                    try await workspace.store.changeCredentialStorage(to: .plaintext, masterPassword: password)
                case .setUpTouchID:
                    try await workspace.store.enableVaultTouchID(password: password)
                }
                keychainCleared = false
            }
        }
        .alert(storageConfirmation == .plaintext ? String(localized: "Switch to Unencrypted Storage?")
            : String(localized: "Move Credentials to macOS Keychain"), isPresented: Binding(
                get: { storageConfirmation != nil },
                set: { if !$0 { storageConfirmation = nil } }
            ), presenting: storageConfirmation) { mode in
            Button("Cancel", role: .cancel) {}
            Button("Move Credentials", role: mode == .plaintext ? .destructive : nil) { migrateWithoutMasterPassword(to: mode) }
        } message: { mode in
            if mode == .plaintext {
                Text("MacTern will save your passwords in plain text and delete its old password entries from macOS Keychain. Anyone who can read the credential file can see your saved passwords.")
            } else {
                Text("MacTern will move your credentials to macOS Keychain and delete the previous unencrypted copy.")
            }
        }
        .alert("Delete Encrypted Credential Vault?", isPresented: $confirmsVaultReset) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Vault", role: .destructive) {
                Task {
                    do { try await workspace.resetCredentialVault() }
                    catch { securityError = error.localizedDescription }
                }
            }
        } message: {
            Text("This permanently deletes the encrypted credentials and switches storage to macOS Keychain. Connection profiles and private key files are kept. You will need to enter the passwords again.")
        }
        .alert("Security", isPresented: Binding(
            get: { securityError != nil },
            set: { if !$0 { securityError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(securityError ?? "")
        }
    }

    @ViewBuilder private var generalSettings: some View {
        Section {
            Picker("Language", selection: $preferences.language) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.title).tag(language)
                }
            }
            .pickerStyle(.menu)
            .disabled(reopening)

            if preferences.languageChangePending {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Reopen MacTern to apply the language change.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Reopen…", action: requestReopen)
                        .workspaceButtonStyle(prominent: true)
                        .disabled(reopening)
                }
            }
        }

        Section {
            Picker("When Closing the Main Window", selection: $preferences.mainWindowCloseBehavior) {
                ForEach(MainWindowCloseBehavior.allCases) { behavior in
                    Text(behavior.title).tag(behavior)
                }
            }
            .pickerStyle(.menu)
        }

        Section {
            Picker("Prevent System Sleep", selection: $preferences.preventSystemSleep) {
                ForEach(TerminalSleepPrevention.Mode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
        } footer: {
            Text("Prevent the system from sleeping while a terminal session is active")
        }
    }

    @ViewBuilder private var securitySettings: some View {
        if workspace.store.storageMode == .encryptedVault {
            touchIDSettings
        }

        credentialStorageSettings

        if workspace.store.storageMode == .keychain {
            keychainSettings
        }

        SSHHostFingerprintSettings(trust: workspace.sshHostTrust, profiles: workspace.store.profiles)
    }

    private var touchIDSettings: some View {
        Section {
            Toggle("Use Touch ID to Unlock the Vault", isOn: Binding(
                get: { workspace.store.vaultTouchIDEnabled },
                set: { required in
                    if required {
                        credentialPrompt = .setUpTouchID
                    } else {
                        do { try workspace.store.disableVaultTouchID() }
                        catch { securityError = error.localizedDescription }
                    }
                }
            ))
            .disabled(workspace.store.isCredentialStorageBusy)
        } footer: {
            Text("Unlock once before the first remote connection after launch. The vault stays unlocked until you lock it or quit MacTern.")
        }
    }

    private var keychainSettings: some View {
        Section("Keychain") {
            Button(role: .destructive) {
                keychainCleared = false
                confirmsKeychainDeletion = true
            } label: {
                Text("Delete MacTern’s Keychain Items…")
                    .foregroundStyle(.red)
            }
            .disabled(workspace.store.isCredentialStorageBusy)
            if workspace.store.isClearingPasswords {
                ProgressView("Deleting Keychain items…").controlSize(.small)
            } else if keychainCleared {
                Text("MacTern’s Keychain items were deleted.").foregroundStyle(.secondary)
            }
        }
    }

    private var credentialStorageSettings: some View {
        Section {
            Picker("Connection Credential Storage", selection: Binding(
                get: { workspace.store.storageMode },
                set: selectCredentialStorage
            )) {
                ForEach(CredentialStorageMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .disabled(workspace.store.isCredentialStorageBusy)

            if workspace.store.storageMode == .encryptedVault {
                LabeledContent("Credential Vault", value: workspace.store.vaultUnlocked
                    ? String(localized: "Unlocked") : String(localized: "Locked"))
                if workspace.store.vaultUnlocked {
                    Button("Lock Vault", action: workspace.store.lockCredentialVault)
                        .disabled(workspace.store.isCredentialStorageBusy)
                } else {
                    if workspace.store.vaultTouchIDEnabled {
                        Button("Unlock with Touch ID…", action: unlockWithTouchID)
                            .disabled(workspace.store.isCredentialStorageBusy)
                    }
                    Button("Unlock with Master Password…") { credentialPrompt = .unlock }
                        .disabled(workspace.store.isCredentialStorageBusy)
                }
                Button("Delete Encrypted Vault…", role: .destructive) { confirmsVaultReset = true }
                    .disabled(workspace.store.isCredentialStorageBusy)

            }

            if workspace.store.migrationCleanupPending {
                Button("Retry Keychain Cleanup") {
                    Task {
                        do { try await workspace.store.retryCredentialMigrationCleanup() }
                        catch { securityError = error.localizedDescription }
                    }
                }
                .disabled(workspace.store.isCredentialStorageBusy)
            }
        } footer: {
            if workspace.store.storageMode == .plaintext {
                Text("Saved SSH login and remote administrator passwords are stored in plain text. Anyone who can read the credential file can see them.")
            } else {
                Text("This setting applies to saved SSH login and remote administrator passwords.")
            }
        }
    }

    private func selectCredentialStorage(_ mode: CredentialStorageMode) {
        let current = workspace.store.storageMode
        guard mode != current else { return }
        switch (current, mode) {
        case (_, .encryptedVault): credentialPrompt = .create
        case (.encryptedVault, .keychain): credentialPrompt = .moveToKeychain
        case (.encryptedVault, .plaintext): credentialPrompt = .moveToPlaintext
        default: storageConfirmation = mode
        }
    }

    private func migrateWithoutMasterPassword(to mode: CredentialStorageMode) {
        Task {
            do {
                try await workspace.store.changeCredentialStorage(to: mode, masterPassword: nil)
                keychainCleared = false
            } catch {
                securityError = error.localizedDescription
            }
        }
    }

    private func unlockWithTouchID() {
        Task {
            do { try await workspace.store.unlockCredentialVaultWithTouchID() }
            catch is CancellationError { return }
            catch { securityError = error.localizedDescription }
        }
    }

    private func clearKeychain() {
        Task {
            do {
                try await workspace.clearSavedSSHPasswords()
                keychainCleared = true
            } catch {
                securityError = error.localizedDescription
            }
        }
    }

    private func requestReopen() {
        if workspace.sessions.contains(where: { $0.state.isOpen }) {
            confirmsReopen = true
        } else {
            reopen()
        }
    }

    private func reopen() {
        reopening = true
        Task {
            do {
                try await preferences.reopenApplication()
            } catch {
                reopenError = error.localizedDescription
                reopening = false
            }
        }
    }
}

private struct SettingsWindowConfiguration: NSViewRepresentable {
    let windowReference: SettingsWindowReference

    func makeNSView(context: Context) -> NSView {
        let view = SidebarHost()
        view.windowReference = windowReference
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class SidebarHost: NSView {
        weak var windowReference: SettingsWindowReference?
        private weak var observedSidebar: NSSplitViewItem?
        private var collapseObservation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else {
                collapseObservation = nil
                observedSidebar = nil
                return
            }
            windowReference?.window = window

            // The Settings scene applies AppKit's preference toolbar style during window setup.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.toolbarStyle = .unified
                self.configureSidebar()
            }
        }

        override func layout() {
            super.layout()
            DispatchQueue.main.async { [weak self] in self?.configureSidebar() }
        }

        private func configureSidebar() {
            let splitView = sequence(first: self as NSView, next: { $0.superview })
                .first { $0 is NSSplitView } as? NSSplitView
            guard let controller = splitView?.delegate as? NSSplitViewController,
                  let sidebar = controller.splitViewItems.first else { return }

            // AppKit uses this limit when the divider is dragged.
            if sidebar.maximumThickness != settingsSidebarMaximumWidth {
                sidebar.maximumThickness = settingsSidebarMaximumWidth
            }

            if observedSidebar !== sidebar {
                observedSidebar = sidebar
                // SwiftUI reapplies the sidebar's default collapse behavior on view updates.
                collapseObservation = sidebar.observe(\.canCollapse, options: [.new]) { [weak self] _, change in
                    guard change.newValue == true else { return }
                    DispatchQueue.main.async { [weak self] in self?.configureSidebar() }
                }
            }

            guard sidebar.canCollapse || sidebar.canCollapseFromWindowResize else { return }
            sidebar.canCollapse = false
            sidebar.canCollapseFromWindowResize = false
        }
    }
}
