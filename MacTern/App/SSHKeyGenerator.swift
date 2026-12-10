import AppKit
import SwiftUI

struct SSHKeyGenerator: View {
    let client: SSHClientMode
    let types: [SSHKeyType]
    let generated: (URL, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var type = SSHKeyType.ed25519
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var issue: String?
    @State private var isGenerating = false

    private var validPassphrase: Bool {
        passphrase == confirmation && (passphrase.isEmpty || SSHPasswordKeychain.isValid(passphrase))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Generate SSH Key").font(.headline)
            Form {
                Picker("Key Type", selection: $type) {
                    ForEach(types) { Text(verbatim: $0.title).tag($0) }
                }
                SecureField("Passphrase (Optional)", text: $passphrase)
                SecureField("Confirm Passphrase", text: $confirmation)
            }
            .disabled(isGenerating)
            Text("MacTern selects the private key for this connection and saves the matching public key beside it.")
                .font(.callout).foregroundStyle(.secondary)
            if let issue {
                Text(issue).font(.callout).foregroundStyle(.red)
            } else if !confirmation.isEmpty, passphrase != confirmation {
                Text("Passphrases do not match.").font(.callout).foregroundStyle(.red)
            } else if !passphrase.isEmpty, !SSHPasswordKeychain.isValid(passphrase) {
                Text("Enter a passphrase under 1,023 UTF-8 bytes with no line breaks or null characters.")
                    .font(.callout).foregroundStyle(.red)
            }
            HStack {
                if isGenerating { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isGenerating)
                Button("Save Key Pair…", action: chooseDestination)
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
                    .disabled(isGenerating || !validPassphrase || !types.contains(type))
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled(isGenerating)
        .onAppear { if !types.contains(type), let first = types.first { type = first } }
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.message = String(localized: "Choose a location and name for the new SSH key pair.")
        panel.nameFieldStringValue = type.suggestedFilename
        panel.showsHiddenFiles = true
        let sshDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if FileManager.default.fileExists(atPath: sshDirectory.path) { panel.directoryURL = sshDirectory }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        issue = nil
        isGenerating = true
        Task {
            defer { isGenerating = false }
            do {
                let signature = try await type.generate(using: client, at: url, passphrase: passphrase)
                passphrase = ""
                confirmation = ""
                generated(url, signature)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
