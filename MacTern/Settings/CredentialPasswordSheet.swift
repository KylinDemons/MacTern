import SwiftUI

struct CredentialPasswordSheet: View {
    enum Purpose: String, Identifiable {
        case create, unlock, moveToKeychain, moveToPlaintext, setUpTouchID

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .create: "Set a Vault Master Password"
            case .unlock: "Unlock Credential Vault"
            case .moveToKeychain: "Move Credentials to macOS Keychain"
            case .moveToPlaintext: "Switch to Unencrypted Storage?"
            case .setUpTouchID: "Set Up Touch ID for the Vault"
            }
        }

        var explanation: LocalizedStringKey {
            switch self {
            case .create: "Choose a master password of at least 12 characters. Keep it for unlock and recovery, even if you set up Touch ID."
            case .unlock: "Enter the master password to use your saved connection credentials."
            case .moveToKeychain: "Enter the vault master password. MacTern will move your saved credentials to macOS Keychain and delete the encrypted vault."
            case .moveToPlaintext: "Enter the vault master password to move your credentials to unencrypted storage. Anyone who can read the credential file can see your saved passwords."
            case .setUpTouchID: "Enter the vault master password, then verify your fingerprint. Touch ID unlock will be available on this Mac."
            }
        }

        var buttonTitle: LocalizedStringKey {
            switch self {
            case .unlock: "Unlock"
            case .setUpTouchID: "Set Up Touch ID"
            case .create, .moveToKeychain, .moveToPlaintext: "Move Credentials"
            }
        }

        func accepts(password: String, confirmation: String) -> Bool {
            if self == .create {
                return password.count >= 12 && password.utf8.elementsEqual(confirmation.utf8)
            }
            return !password.isEmpty
        }
    }

    let purpose: Purpose
    var notice: String? = nil
    var migrationSource: CredentialStorageMode = .keychain
    let action: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var issue: String?
    @State private var working = false
    @FocusState private var passwordFocused: Bool

    private var canSubmit: Bool {
        !working && purpose.accepts(password: password, confirmation: confirmation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(purpose.title).font(.headline)
            Text(purpose.explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if purpose == .create {
                Group {
                    if migrationSource == .plaintext {
                        Text("MacTern will move your credentials to the encrypted vault and delete the previous unencrypted copy.")
                    } else {
                        Text("MacTern will move your credentials to the encrypted vault and delete the related password entries from macOS Keychain.")
                    }
                }
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let notice {
                Text(notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            CredentialPasswordFields(purpose: purpose, password: $password, confirmation: $confirmation,
                                     passwordFocus: $passwordFocused)
            if let issue {
                Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                Button(action: submit) { Text(purpose.buttonTitle) }
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(22)
        .frame(width: 430)
        .onAppear { passwordFocused = true }
        .interactiveDismissDisabled(working)
    }

    private func submit() {
        guard canSubmit else { return }
        working = true
        issue = nil
        Task {
            defer {
                password = ""
                confirmation = ""
                working = false
            }
            do {
                try await action(password)
                dismiss()
            } catch is CancellationError {
                passwordFocused = true
            } catch {
                issue = error.localizedDescription
                passwordFocused = true
            }
        }
    }
}

struct CredentialPasswordFields: View {
    let purpose: CredentialPasswordSheet.Purpose
    @Binding var password: String
    @Binding var confirmation: String
    let passwordFocus: FocusState<Bool>.Binding

    var body: some View {
        SecureField("Master Password", text: $password)
            .focused(passwordFocus)
        if purpose == .create {
            SecureField("Confirm Master Password", text: $confirmation)
        }
    }
}
