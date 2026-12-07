import SwiftUI

enum ProcessRefreshInterval: Int, CaseIterable {
    case oneSecond = 1
    case twoSeconds = 2
    case fiveSeconds = 5

    var duration: Duration { .seconds(rawValue) }
}

struct ProcessWorkspaceControls: View {
    @Binding var query: String
    @Binding var interval: ProcessRefreshInterval
    var searchHelp: LocalizedStringResource = "Search by process name, PID, or user."
    let refreshDisabled: Bool
    let refresh: () -> Void

    var body: some View {
        WorkspaceControlGroup {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Search processes", text: $query)
                        .textFieldStyle(.plain)
                        .help(Text(searchHelp))
                }
                .padding(.horizontal, 10)
                .frame(height: 29)
                .workspaceControlSurface()

                Picker("Auto Refresh Interval", selection: $interval) {
                    ForEach(ProcessRefreshInterval.allCases, id: \.self) { interval in
                        Text(interval.duration, format: .units(allowed: [.seconds], width: .wide))
                            .tag(interval)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .help("Auto Refresh Interval")

                Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    .workspaceButtonStyle()
                    .disabled(refreshDisabled)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
