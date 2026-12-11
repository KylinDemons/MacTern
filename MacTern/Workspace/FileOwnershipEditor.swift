import SwiftUI

struct FileOwnershipEditor: View {
    private enum Mode: String {
        case names, numeric
    }

    private enum Field: Hashable {
        case owner, group

        var title: LocalizedStringKey { self == .owner ? "File Owner" : "File Group" }
        var numericTitle: LocalizedStringKey { self == .owner ? "UID" : "GID" }
        var missingMessage: LocalizedStringKey { self == .owner ? "User does not exist." : "Group does not exist." }
    }

    let selection: FileSelection
    let shell: RemoteFileShell
    let administratorEnabled: Bool
    let apply: (RemoteOwnershipChange, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mode = Mode.names
    @State private var names = RemoteOwnershipNames()
    @State private var uidText = ""
    @State private var gidText = ""
    @State private var recursively = false
    @State private var accounts: RemoteAccountDirectory?
    @State private var failedToLoadAccounts = false
    @State private var openPicker: Field?
    @State private var validation: (names: RemoteOwnershipNames, result: RemoteOwnershipValidation?)?
    @State private var confirmsNumeric = false
    @State private var needsAdministrator = false

    private var requestedNames: RemoteOwnershipNames? {
        guard mode == .names else { return nil }
        let trimmed = RemoteOwnershipNames(owner: names.owner.trimmingCharacters(in: .whitespaces),
                                           group: names.group.trimmingCharacters(in: .whitespaces))
        return trimmed.owner.isEmpty && trimmed.group.isEmpty ? nil : trimmed
    }

    private var ownerID: UInt32? { RemoteOwnershipChange.numericID(uidText) }
    private var groupID: UInt32? { RemoteOwnershipChange.numericID(gidText) }

    private var canApply: Bool {
        switch mode {
        case .names:
            guard let requestedNames, validation?.names == requestedNames, let result = validation?.result else {
                return false
            }
            return result.userExists && result.groupExists
        case .numeric:
            return (ownerID != nil || groupID != nil) && (uidText.isEmpty || ownerID != nil)
                && (gidText.isEmpty || groupID != nil)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Change Owner").font(.headline)
                Text(verbatim: selection.summary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(selection.summary)
            }

            Picker("Ownership Input", selection: $mode) {
                Text("User and Group Names").tag(Mode.names)
                Text("Numeric UID / GID").tag(Mode.numeric)
            }
            .pickerStyle(.segmented)
            .appAccentTint()
            .labelsHidden()

            ownershipField(.owner)
            ownershipField(.group)

            HStack(spacing: 8) {
                if selection.containsDirectory {
                    Toggle("Recursive", isOn: $recursively)
                        .toggleStyle(.checkbox)
                        .help("Also change the ownership of all contents. Symbolic links are skipped.")
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .workspaceButtonStyle()
                    .keyboardShortcut(.cancelAction)
                Button("Apply", action: requestApply)
                    .workspaceButtonStyle(prominent: true)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canApply)
            }
        }
        .padding(22)
        .frame(width: 460)
        .task { await loadAccounts() }
        .task(id: requestedNames) { await validateNames(requestedNames) }
        .alert("Apply Numeric UID / GID?", isPresented: $confirmsNumeric) {
            Button("Cancel", role: .cancel) {}
            Button("Apply", role: .destructive) {
                submit(.numeric(uid: ownerID, gid: groupID))
            }
        } message: {
            Text("Numeric IDs may not belong to a user or group on this host. Applying them can make files inaccessible.")
        }
        .alert("File Operation Failed", isPresented: $needsAdministrator) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Enable Administrator Permissions to change ownership by numeric UID / GID.")
        }
    }

    private func ownershipField(_ field: Field) -> some View {
        let value = field == .owner
            ? (mode == .names ? $names.owner : $uidText)
            : (mode == .names ? $names.group : $gidText)
        let title = mode == .names ? field.title : field.numericTitle
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title)
                    .frame(width: 68, alignment: .leading)
                TextField(title, text: value, prompt: currentValue(for: field).map { Text(verbatim: $0) })
                    .labelsHidden()
                    .accessibilityLabel(Text(title))
                    .textFieldStyle(.roundedBorder)
                if mode == .names {
                    Button {
                        openPicker = field
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .workspaceButtonStyle()
                    .accessibilityLabel(field == .owner ? Text("Choose User") : Text("Choose Group"))
                    .popover(isPresented: Binding(
                        get: { openPicker == field },
                        set: { if !$0, openPicker == field { openPicker = nil } }
                    ), arrowEdge: .top) {
                        accountPicker(for: field, value: value)
                    }
                }
            }
            if let message = error(for: field, value: value.wrappedValue) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.leading, 76)
            }
        }
    }

    @ViewBuilder
    private func accountPicker(for field: Field, value: Binding<String>) -> some View {
        if let accounts {
            let choices = field == .owner ? accounts.users : accounts.groups
            if choices.isEmpty {
                Text("No accounts to choose from.").padding()
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(choices) { account in
                            Button {
                                value.wrappedValue = account.name
                                openPicker = nil
                            } label: {
                                HStack {
                                    Text(verbatim: account.name).lineLimit(1)
                                    Spacer()
                                    Text(verbatim: String(account.number))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(width: 275, height: 260)
            }
        } else if failedToLoadAccounts {
            Text("Could not load users and groups from the host.").padding()
        } else {
            ProgressView().padding()
        }
    }

    private func currentValue(for field: Field) -> String? {
        guard let file = selection.singleFile else { return nil }
        let id = field == .owner ? file.ownerID : file.groupID
        if mode == .names {
            if field == .owner, let name = file.ownerName { return name }
            let choices = field == .owner ? accounts?.users : accounts?.groups
            if let name = choices?.first(where: { $0.number == id })?.name { return name }
        }
        return id.map(String.init)
    }

    private func error(for field: Field, value: String) -> LocalizedStringKey? {
        if mode == .numeric {
            return !value.isEmpty && RemoteOwnershipChange.numericID(value) == nil ? "Invalid input" : nil
        }
        guard let requestedNames, validation?.names == requestedNames else { return nil }
        let supplied = field == .owner ? requestedNames.owner : requestedNames.group
        guard !supplied.isEmpty else { return nil }
        guard let result = validation?.result else { return "Could not verify the user or group on the host." }
        let exists = field == .owner ? result.userExists : result.groupExists
        return exists ? nil : field.missingMessage
    }

    private func loadAccounts() async {
        do {
            accounts = try await shell.listOwnershipAccounts()
        } catch where !Task.isCancelled {
            failedToLoadAccounts = true
        } catch {}
    }

    private func validateNames(_ request: RemoteOwnershipNames?) async {
        guard let request else { return }
        do {
            try await Task.sleep(for: .milliseconds(250))
            let result = try await shell.validateOwnershipNames(request)
            try Task.checkCancellation()
            validation = (request, result)
        } catch where !Task.isCancelled {
            validation = (request, nil)
        } catch {}
    }

    private func requestApply() {
        guard canApply else { return }
        switch mode {
        case .names:
            if let requestedNames { submit(.names(requestedNames)) }
        case .numeric:
            if administratorEnabled { confirmsNumeric = true } else { needsAdministrator = true }
        }
    }

    private func submit(_ change: RemoteOwnershipChange) {
        apply(change, recursively)
        dismiss()
    }
}
