import SwiftUI

struct FilePermissionsEditor: View {
    let selection: FileSelection
    let apply: (RemoteFilePermissions, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var octalText: String
    @State private var permissions: RemoteFilePermissions?
    @State private var recursively = false

    init(selection: FileSelection, apply: @escaping (RemoteFilePermissions, Bool) -> Void) {
        self.selection = selection
        self.apply = apply
        let current = selection.files.first?.permissions
        let common = selection.files.allSatisfy { $0.permissions?.bits == current?.bits } ? current : nil
        _octalText = State(initialValue: common?.octal ?? "")
        _permissions = State(initialValue: common ?? selection.singleFile.map { _ in RemoteFilePermissions(bits: 0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Change Permissions").font(.headline)
                Text(verbatim: selection.summary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(selection.summary)
            }

            permissionGrid
                .disabled(permissions == nil)

            Divider()
            octalField

            HStack(spacing: 8) {
                if selection.containsDirectory {
                    Toggle("Recursive", isOn: $recursively)
                        .toggleStyle(.checkbox)
                        .help("Apply the permissions to this folder and all its contents. Symbolic links are skipped.")
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .workspaceButtonStyle()
                    .keyboardShortcut(.cancelAction)
                Button("Apply") {
                    guard let permissions = RemoteFilePermissions(octal: octalText) else { return }
                    apply(permissions, recursively)
                    dismiss()
                }
                .workspaceButtonStyle(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(RemoteFilePermissions(octal: octalText) == nil)
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    private var permissionGrid: some View {
        Grid(horizontalSpacing: 18, verticalSpacing: 10) {
            GridRow {
                Color.clear.frame(width: 0, height: 0)
                Text("Read")
                Text("Write")
                Text("Execute")
                Text("Special Permissions").gridColumnAlignment(.leading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            permissionRow(String(localized: "File Owner"), shift: 6, special: "Setuid", specialBit: 0o4000,
                          help: "When an executable runs, its effective user ID is set to the file owner’s user ID.")
            permissionRow(String(localized: "File Group"), shift: 3, special: "Setgid", specialBit: 0o2000,
                          help: "An executable runs with the file’s group as its effective group. New items in a directory inherit the directory’s group.")
            permissionRow(String(localized: "Others"), shift: 0, special: "Sticky Bit", specialBit: 0o1000,
                          help: "In a writable directory, only the item owner, the directory owner, or a privileged user can delete or rename the item.")
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity)
    }

    private func permissionRow(_ scope: String, shift: Int, special: LocalizedStringKey,
                               specialBit: UInt32, help: LocalizedStringKey) -> some View {
        GridRow {
            Text(verbatim: scope).gridColumnAlignment(.leading)
            accessToggle(String(localized: "Read"), scope: scope, bit: 0o4 << shift)
            accessToggle(String(localized: "Write"), scope: scope, bit: 0o2 << shift)
            accessToggle(String(localized: "Execute"), scope: scope, bit: 0o1 << shift)
            Toggle(special, isOn: selection(for: specialBit))
                .help(Text(help))
        }
    }

    private func accessToggle(_ operation: String, scope: String, bit: UInt32) -> some View {
        Toggle("\(scope) · \(operation)", isOn: selection(for: bit))
            .labelsHidden()
    }

    private func selection(for bit: UInt32) -> Binding<Bool> {
        Binding {
            (permissions?.bits ?? 0) & bit != 0
        } set: { enabled in
            guard let permissions else { return }
            let bits = enabled ? permissions.bits | bit : permissions.bits & ~bit
            let updated = RemoteFilePermissions(bits: bits)
            self.permissions = updated
            octalText = updated.octal
        }
    }

    private var octalField: some View {
        let parsed = RemoteFilePermissions(octal: octalText)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("Octal Permissions")
                TextField("Octal Permissions", text: Binding {
                    octalText
                } set: { value in
                    octalText = value
                    if let parsed = RemoteFilePermissions(octal: value) { permissions = parsed }
                }, prompt: Text(verbatim: "0755 / 755"))
                .labelsHidden()
                .font(.body.monospaced())
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)

                if let parsed {
                    Text(verbatim: parsed.symbolic)
                        .font(.body.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            if !octalText.isEmpty, parsed == nil {
                Text("Invalid input")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if permissions == nil {
                Text("Enter the permissions to apply to all selected items.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
