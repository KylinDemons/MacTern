import Charts
import SwiftUI

struct ConnectionOverview: View {
    let workspace: WorkspaceModel
    let host: HostProfile
    @State private var details: HostDetails?
    @State private var issue: String?
    @State private var checking = true
    @State private var devicePresent: Bool?
    @State private var refresh = UUID()

    private var history: MonitorHistory { workspace.history(for: host) }
    private var latest: MetricSample? { history.samples.last }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if host.kind == .serial || host.kind == .telnet {
                    connectionCard
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 14) {
                            connectionCard.frame(minWidth: 246, maxWidth: .infinity)
                            hostCard.frame(minWidth: 246, maxWidth: .infinity)
                        }
                        VStack(spacing: 14) {
                            connectionCard
                            hostCard
                        }
                    }

                    if host.kind == .local || details?.supportsMetrics == true {
                        liveMetrics
                    }
                }
            }
            .frame(maxWidth: 1060)
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .task(id: refresh) {
            if host.kind == .serial {
                await watchSerialDevice()
            } else if host.kind != .telnet, await readHostDetails(), details?.supportsMetrics == true {
                await history.poll(host, using: workspace.ssh)
            }
        }
    }

    private var connectionCard: some View {
        overviewCard(String(localized: "Connection"), icon: "link") {
            HStack(spacing: 8) {
                Circle().fill(status.color).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(status.title).font(.callout.weight(.medium))
                Spacer()
                if host.kind == .ssh {
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
                        .labelStyle(.iconOnly)
                        .workspaceButtonStyle()
                        .disabled(checking)
                }
            }

            detailRows(connectionRows)

            if let issue {
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .help(issue)
                Button("Open Terminal", action: workspace.openCurrentTerminal)
                    .workspaceButtonStyle(prominent: true)
            } else if host.kind == .telnet,
                      !workspace.terminals(for: host).contains(where: { $0.state.isOpen }) {
                Button("Connect", action: workspace.openCurrentTerminal)
                    .workspaceButtonStyle(prominent: true)
            }
        }
    }

    private var hostCard: some View {
        overviewCard(String(localized: "Host Details"), icon: "info.circle") {
            if let details {
                detailRows([
                    (String(localized: "Host Name"), details.name),
                    (String(localized: "Operating System"), details.system),
                    (String(localized: "Architecture"), details.architecture),
                    ("CPU", details.processor),
                    (String(localized: "Logical Cores"), details.logicalCores?.formatted()),
                    (String(localized: "Uptime"), latest?.uptime.map(MetricDisplay.uptime))
                ])
            } else if checking {
                ProgressView("Reading host details…").controlSize(.small)
            } else {
                Text("Host details are unavailable.").foregroundStyle(.secondary)
            }
        }
    }

    private var connectionRows: [(String, String?)] {
        switch host.kind {
        case .local:
            return [
                (String(localized: "Connection type"), host.kind.title),
                (String(localized: "User"), NSUserName())
            ]
        case .ssh:
            return [
                (String(localized: "Connection type"), host.kind.title),
                (String(localized: "Authentication Method"), host.authentication.method.title),
                (String(localized: "Host"), host.address),
                (String(localized: "User"), host.user.isEmpty ? String(localized: "From SSH config") : host.user),
                (String(localized: "Port"), host.port.map(String.init) ?? String(localized: "From SSH config")),
                (String(localized: "Jump Hosts"),
                 host.jumpChain.isEmpty ? nil : host.jumpChain.map { host.name(for: $0) }.joined(separator: " → "))
            ]
        case .telnet:
            return [
                (String(localized: "Connection type"), host.kind.title),
                (String(localized: "Host"), host.address),
                (String(localized: "Port"), String(host.telnetPort))
            ]
        case .serial:
            return [
                (String(localized: "Connection type"), host.kind.title),
                (String(localized: "Device"), host.serial.device),
                (String(localized: "Baud rate"), String(host.serial.baud)),
                (String(localized: "Data bits"), String(host.serial.dataBits)),
                (String(localized: "Parity"), host.serial.parity.title),
                (String(localized: "Stop bits"), String(host.serial.stopBits)),
                (String(localized: "Hardware flow control (RTS/CTS)"),
                 host.serial.hardwareFlow ? String(localized: "On") : String(localized: "Off"))
            ]
        }
    }

    private var status: (title: String, color: Color) {
        switch host.kind {
        case .local:
            return (String(localized: "Local"), .green)
        case .ssh:
            if checking { return (String(localized: "Checking…"), .secondary) }
            if issue != nil { return (String(localized: "Connection check failed"), .orange) }
            if details?.supportsMetrics == true, history.issue != nil {
                return (String(localized: "Metrics unavailable"), .orange)
            }
            return (String(localized: "Reachable"), .green)
        case .telnet:
            let sessions = workspace.terminals(for: host)
            if sessions.contains(where: { $0.state == .running }) {
                return (String(localized: "Connected"), .green)
            }
            if sessions.contains(where: { $0.state == .connecting }) {
                return (String(localized: "Connecting…"), .secondary)
            }
            return (String(localized: "Disconnected"), .secondary)
        case .serial:
            guard let devicePresent else { return (String(localized: "Checking…"), .secondary) }
            if !devicePresent { return (String(localized: "Device unavailable"), .orange) }
            if workspace.terminals(for: host).contains(where: { $0.state == .running }) {
                return (String(localized: "Console open"), .green)
            }
            return (String(localized: "Device detected"), .green)
        }
    }

    private var liveMetrics: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Live Metrics").font(.headline)
                Spacer()
                if let latest {
                    Label(latest.date.formatted(date: .omitted, time: .standard), systemImage: "clock")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let issue = history.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            let samples = history.samples.suffix(28)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 168), spacing: 12)], spacing: 12) {
                OverviewMetric(
                    title: "CPU", icon: "cpu", color: .blue,
                    value: MetricDisplay.percentage(latest?.cpuUsage), detail: details?.processor,
                    points: samples.map(\.cpuUsage), upperBound: 100
                )
                OverviewMetric(
                    title: String(localized: "Memory"), icon: "memorychip", color: .purple,
                    value: MetricDisplay.percentage(latest?.memoryUsage),
                    detail: capacity(used: latest?.memoryUsed, total: latest?.memoryTotal),
                    points: samples.map(\.memoryUsage), upperBound: 100
                )
                OverviewMetric(
                    title: String(localized: "Disk"), icon: "internaldrive", color: .orange,
                    value: MetricDisplay.percentage(latest?.diskUsage),
                    detail: capacity(used: latest?.diskUsed, total: latest?.diskTotal),
                    points: samples.map(\.diskUsage), upperBound: 100
                )
                if host.kind == .ssh {
                    OverviewMetric(
                        title: String(localized: "Network"), icon: "network", color: .teal,
                        value: "↓ \(MetricDisplay.rate(latest?.receivedPerSecond))",
                        detail: "↑ \(MetricDisplay.rate(latest?.sentPerSecond))",
                        points: samples.map(\.receivedPerSecond)
                    )
                }
            }
        }
    }

    private func capacity(used: UInt64?, total: UInt64?) -> String? {
        guard let used, let total else { return nil }
        return String(localized: "\(MetricDisplay.bytes(used)) of \(MetricDisplay.bytes(total))")
    }

    private func overviewCard<Content: View>(_ title: String, icon: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
        .workspaceCard()
    }

    private func detailRows(_ rows: [(String, String?)]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            ForEach(rows.indices, id: \.self) { index in
                if let value = rows[index].1 {
                    GridRow(alignment: .firstTextBaseline) {
                        Text(rows[index].0)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(value)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .font(.callout)
    }

    private func readHostDetails() async -> Bool {
        checking = true
        issue = nil
        do {
            let result = try await HostDetails.read(host, using: workspace.ssh)
            try Task.checkCancellation()
            details = result
        } catch {
            guard !Task.isCancelled else { return false }
            issue = error.localizedDescription
        }
        checking = false
        return issue == nil
    }

    private func watchSerialDevice() async {
        while !Task.isCancelled {
            devicePresent = SerialDevice.available().contains { $0.path == host.serial.device }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
        }
    }
}

private struct OverviewMetric: View {
    let title: String
    let icon: String
    let color: Color
    let value: String
    let detail: String?
    let points: [Double?]
    var upperBound: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.callout.weight(.medium))
                .foregroundStyle(color)
            Text(value)
                .font(.system(size: 27, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Text(detail ?? "—")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(detail ?? "")
            trend
                .frame(height: 32)
                .accessibilityHidden(true)
        }
        .workspaceCard()
    }

    @ViewBuilder private var trend: some View {
        if points.compactMap({ $0 }).count > 1 {
            Chart {
                ForEach(points.indices, id: \.self) { index in
                    if let value = points[index] {
                        AreaMark(x: .value("Time", index), y: .value("Usage", value))
                            .foregroundStyle(color.opacity(0.12))
                        LineMark(x: .value("Time", index), y: .value("Usage", value))
                            .foregroundStyle(color)
                            .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            .chartXScale(domain: 0...max(points.count - 1, 1))
            .chartYScale(domain: 0...max(upperBound ?? points.compactMap({ $0 }).max() ?? 0, 1))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
        } else {
            Capsule()
                .fill(.quaternary)
                .frame(height: 1)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}
