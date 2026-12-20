import SwiftUI

struct SSHSystemOutput: View {
    enum EventChannel: String, CaseIterable, Identifiable {
        case system = "System"
        case application = "Application"

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .system: "System"
            case .application: "Application"
            }
        }

        var capability: String { "journal-" + rawValue.lowercased() }
    }

    let host: HostProfile
    let ssh: OpenSSH
    let tool: SystemTool
    let capabilities: SSHHostCapabilities
    @State private var reload = UUID()
    @State private var channel = EventChannel.system
    @State private var search = ""
    @State private var output: String?
    @State private var issue: String?
    @State private var isLoading = false

    private var channels: [EventChannel] {
        EventChannel.allCases.filter { capabilities.features.contains($0.capability) }
    }

    private var effectiveChannel: EventChannel {
        channels.contains(channel) ? channel : channels.first ?? .system
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if capabilities.platform == .windows, tool == .journal, !channels.isEmpty {
                    Picker("Event Log", selection: Binding(get: { effectiveChannel }, set: { channel = $0 })) {
                        ForEach(channels) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                }
                TextField("Search", text: $search)
                    .textFieldStyle(.roundedBorder)
                Button("Refresh", systemImage: "arrow.clockwise") { reload = UUID() }
                    .workspaceButtonStyle()
                    .disabled(isLoading)
            }
            .padding(12)
            Divider()
            if let issue {
                ContentUnavailableView {
                    Label(tool.title(for: capabilities.platform), systemImage: tool.icon)
                } description: {
                    Text(issue).textSelection(.enabled)
                }
            } else if let output {
                let rows = search.isEmpty ? output : output.components(separatedBy: "\n")
                    .filter { $0.localizedStandardContains(search) }.joined(separator: "\n")
                if rows.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView {
                        Label("No Results", systemImage: tool.icon)
                    }
                } else {
                    LogTextView(output: rows, startsAtEnd: false, wrapsLines: tool == .journal)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: Request(reload: reload, channel: effectiveChannel)) {
            await refresh(channel: effectiveChannel)
        }
    }

    private struct Request: Equatable {
        let reload: UUID
        let channel: EventChannel
    }

    private func refresh(channel: EventChannel) async {
        isLoading = true
        output = nil
        issue = nil
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            let output = try await Self.read(tool, on: host, using: ssh, platform: capabilities.platform, channel: channel)
            try Task.checkCancellation()
            self.output = output
            issue = nil
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    static func read(_ tool: SystemTool, on host: HostProfile, using ssh: OpenSSH, platform: SSHPlatform,
                     channel: EventChannel = .system) async throws -> String {
        if platform == .windows {
            let script: String
            switch tool {
            case .journal:
                script = #"""
                    try {
                        Get-WinEvent -LogName '\#(channel.rawValue)' -MaxEvents 150 -ErrorAction Stop |
                            Format-List TimeCreated, Id, LevelDisplayName, ProviderName, Message | Out-String -Width 160
                    } catch {
                        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
                    }
                    """#
            case .services:
                script = "Get-Service -ErrorAction Stop | Sort-Object DisplayName | Format-Table -AutoSize | Out-String -Width 200"
            case .processes:
                script = #"""
                    Get-Process -ErrorAction Stop | Sort-Object Id |
                        Format-Table Id, ProcessName, CPU, WorkingSet64, Handles -AutoSize | Out-String -Width 180
                    """#
            case .containers, .firewall:
                return ""
            }
            let output = try await ssh.runOutput(SSHPlatform.powerShell("$ErrorActionPreference = 'Stop'\n" + script),
                                                 on: host, timeout: 20, stdoutTailLimit: 1_048_576)
            return try output.checkedText()
        }

        let script = switch tool {
        case .journal:
            #"""
            set -o pipefail
            /usr/bin/log show --last 2m --style compact | tail -n 151
            """#
        case .services: "exec /bin/launchctl list"
        default: ""
        }
        let output = try await SSHRemoteShell(host: host, ssh: ssh).run(script, [], timeout: 20)
        return try output.checkedText()
    }
}
