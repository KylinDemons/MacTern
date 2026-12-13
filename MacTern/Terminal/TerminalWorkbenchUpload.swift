import AppKit
import SwiftUI

struct WorkbenchUpload: Identifiable {
    struct Target {
        let host: HostProfile
        let capabilities: SSHHostCapabilities
        let fileProtocol: SSHFileProtocol

        func directory(_ path: String, using ssh: OpenSSH) async throws -> String {
            let client: any RemoteFileClient
            switch fileProtocol {
            case .sftp: client = SFTPClient(host: host, ssh: ssh)
            case .scp: client = SCPClient(host: host, ssh: ssh)
            }
            return try await client.list(path).path
        }
    }

    let id = UUID()
    let files: [URL]
    let targets: [Target]
}

struct WorkbenchUploadSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var folder = "."
    @State private var isPreparing = false
    let request: WorkbenchUpload
    let enqueue: (String) -> Void

    var body: some View {
        let path = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 13) {
            Text("Upload Files").font(.headline)
            Text("Files: \(request.files.count) · SSH destinations: \(request.targets.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(request.targets.map(\.host)) { host in
                        Label(host.name, systemImage: "server.rack")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(CGFloat(request.targets.count) * 22, 110))
            TextField("Remote Folder", text: $folder)
                .disabled(isPreparing)
            Text("Use “.” for each host’s default login directory.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if isPreparing {
                    ProgressView().controlSize(.small)
                    Text("Checking remote folders…").font(.caption)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.disabled(isPreparing)
                Button("Upload") {
                    isPreparing = true
                    enqueue(path)
                }
                .keyboardShortcut(.defaultAction)
                .workspaceButtonStyle(prominent: true)
                .disabled(isPreparing || path.isEmpty || path.contains("\u{0}") || path.utf8.count > 4096)
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled(isPreparing)
    }
}
