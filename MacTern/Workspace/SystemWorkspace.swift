import SwiftUI

struct SystemWorkspace: View {
    let host: HostProfile
    let ssh: OpenSSH
    let tool: SystemTool
    @State private var output: String?
    @State private var issue: String?
    @State private var request = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(tool.title, systemImage: tool.icon)
                    .font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { request = UUID() }
                    .workspaceButtonStyle()
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 10)
            if let issue {
                ContentUnavailableView {
                    Label("\(tool.title) Unavailable", systemImage: "exclamationmark.circle")
                } description: {
                    Text(issue).textSelection(.enabled)
                }
            } else if let output {
                if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView("No \(tool.title)", systemImage: tool.icon)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Text(output)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            } else {
                ProgressView("Loading \(tool.title.localizedLowercase)…")
                    .frame(maxHeight: .infinity)
            }
        }
        .task(id: request) {
            guard let command = tool.command else { return }
            issue = nil
            output = nil
            do {
                let result = try await ssh.run(command, on: host, unavailableMessage: tool.unavailableMessage)
                if !Task.isCancelled { output = result }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}
