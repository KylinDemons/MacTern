import AppKit
import SwiftUI

struct SSHHostFingerprintSettings: View {
    private enum Deletion {
        case one(SSHHostTrustStore.Fingerprint)
        case all

        var title: LocalizedStringKey {
            switch self {
            case .one: "Delete This Host Fingerprint?"
            case .all: "Delete All Saved Host Fingerprints?"
            }
        }

        var buttonTitle: LocalizedStringKey {
            switch self {
            case .one: "Delete Fingerprint"
            case .all: "Delete All Fingerprints"
            }
        }
    }

    let trust: SSHHostTrustStore
    let profiles: [HostProfile]

    @State private var deletion: Deletion?
    @State private var error: String?

    var body: some View {
        let names = Dictionary(profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let fingerprints = trust.fingerprints.sorted {
            let lhs = names[$0.profileID] ?? $0.key.destination
            let rhs = names[$1.profileID] ?? $1.key.destination
            if lhs != rhs { return lhs.localizedStandardCompare(rhs) == .orderedAscending }
            return $0.key.destination.localizedStandardCompare($1.key.destination) == .orderedAscending
        }

        Section {
            if fingerprints.isEmpty {
                Text("No saved host fingerprints.")
                    .foregroundStyle(.secondary)
            }
            ForEach(fingerprints) { fingerprint in
                fingerprintRow(fingerprint, name: names[fingerprint.profileID])
            }
            if !fingerprints.isEmpty {
                Button("Delete All Fingerprints…", role: .destructive) { deletion = .all }
                    .foregroundStyle(.red)
            }
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Saved Host Fingerprints")
        } footer: {
            Text("MacTern uses its own saved fingerprints to verify SSH hosts. Deleted fingerprints must be verified again on the next connection.")
        }
        .alert(deletion?.title ?? "Delete Fingerprint", isPresented: Binding(
            get: { deletion != nil },
            set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { deletion in
            Button("Cancel", role: .cancel) {}
            Button(deletion.buttonTitle, role: .destructive) { delete(deletion) }
        } message: { _ in
            Text("You’ll be asked to verify the affected host fingerprints the next time you establish an SSH connection.")
        }
    }

    private func fingerprintRow(_ fingerprint: SSHHostTrustStore.Fingerprint, name: String?) -> some View {
        let key = fingerprint.key
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(name ?? key.destination)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button("Copy Fingerprint", systemImage: "document.on.document") {
                    let lines = [name, key.destination, key.type, key.sha256, key.md5].compactMap { $0 }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                }
                .help("Copy Fingerprint")
                Button("Delete Fingerprint", systemImage: "trash", role: .destructive) {
                    deletion = .one(fingerprint)
                }
                .foregroundStyle(.red)
                .help("Delete Fingerprint")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            Text(verbatim: name == nil ? key.type : "\(key.destination) · \(key.type)")
                .foregroundStyle(.secondary)
            Text(verbatim: "\(key.sha256)\n\(key.md5)")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    private func delete(_ deletion: Deletion) {
        do {
            switch deletion {
            case .one(let fingerprint): try trust.forget(fingerprint)
            case .all: try trust.forgetAll()
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
