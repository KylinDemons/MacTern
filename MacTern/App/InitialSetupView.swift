import AppKit
import SwiftUI

struct InitialSetupView: View {
    let store: HostStore
    let complete: () throws -> Void

    @State private var storageMode: CredentialStorageMode
    @State private var password = ""
    @State private var confirmation = ""
    @State private var isFinishing = false
    @State private var issue: String?
    @FocusState private var passwordFocused: Bool

    init(store: HostStore, complete: @escaping () throws -> Void) {
        self.store = store
        self.complete = complete
        _storageMode = State(initialValue: store.storageMode)
    }

    private var passwordPurpose: CredentialPasswordSheet.Purpose? {
        guard storageMode != store.storageMode else { return nil }
        switch (store.storageMode, storageMode) {
        case (_, .encryptedVault): return .create
        case (.encryptedVault, .keychain): return .moveToKeychain
        case (.encryptedVault, .plaintext): return .moveToPlaintext
        default: return nil
        }
    }

    private var canFinish: Bool {
        !isFinishing && !store.isCredentialStorageBusy
            && (passwordPurpose?.accepts(password: password, confirmation: confirmation) ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                Text("Welcome to MacTern")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    LocalNetworkPermissionControls()
                    LocalNetworkPermissionControls.settingsFootnote
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Connection Credential Storage")
                            .font(.headline)
                            .accessibilityHidden(true)
                        Spacer()
                        Picker("Connection Credential Storage", selection: $storageMode) {
                            ForEach(CredentialStorageMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    storageDescription
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let passwordPurpose {
                        CredentialPasswordFields(purpose: passwordPurpose, password: $password, confirmation: $confirmation,
                                                 passwordFocus: $passwordFocused)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            .onChange(of: storageMode) {
                password = ""
                confirmation = ""
                issue = nil
            }
            .disabled(isFinishing)

            if let issue {
                Text(issue)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if isFinishing { ProgressView().controlSize(.small) }
                Button("Finish Setup", action: finish)
                    .buttonStyle(.borderedProminent)
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canFinish)
            }
        }
        .padding(22)
        .frame(width: 550)
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var storageDescription: some View {
        switch storageMode {
        case .keychain:
            Text("Save SSH login and remote administrator passwords in the macOS Keychain.")
        case .encryptedVault:
            Text("Protect saved passwords with a master password in the MacTern encrypted vault.")
        case .plaintext:
            Text("Saved SSH login and remote administrator passwords are stored in plain text. Anyone who can read the credential file can see them.")
        }
        if let passwordPurpose {
            Text(passwordPurpose.explanation)
        }
    }

    private func finish() {
        guard canFinish else { return }
        let destination = storageMode
        let masterPassword = passwordPurpose == nil ? nil : password
        password = ""
        confirmation = ""
        isFinishing = true
        issue = nil
        Task {
            defer { isFinishing = false }
            do {
                if destination != store.storageMode {
                    try await store.changeCredentialStorage(to: destination, masterPassword: masterPassword,
                                                            includeUnreferencedKeychainItems: false)
                }
                try complete()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
