import Charts
import SwiftUI

struct MonitorWorkspace: View {
    let host: HostProfile
    let ssh: OpenSSH
    let history: MonitorHistory

    private var latest: MetricSample? { history.samples.last }
    private var memoryTitle: String { String(localized: "Memory") }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Live Monitor").font(.title2.weight(.semibold))
                        Text("Linux system metrics over SSH")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let latest {
                        Label(latest.date.formatted(date: .omitted, time: .standard), systemImage: "clock")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let issue = history.issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .font(.callout)
                        .textSelection(.enabled)
                } else if latest == nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Collecting the first sample…").foregroundStyle(.secondary)
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 12) {
                    metric("CPU", value: MetricDisplay.percentage(latest?.cpuUsage), icon: "cpu")
                    metric(memoryTitle, value: MetricDisplay.percentage(latest?.memoryUsage), icon: "memorychip")
                    metric(String(localized: "Disk"), value: MetricDisplay.percentage(latest?.diskUsage), icon: "internaldrive")
                    metric(String(localized: "Uptime"), value: MetricDisplay.uptime(latest?.uptime), icon: "clock.arrow.circlepath")
                }

                usageChart
                HStack(spacing: 12) {
                    metric(String(localized: "Received"), value: MetricDisplay.rate(latest?.receivedPerSecond), icon: "arrow.down")
                    metric(String(localized: "Sent"), value: MetricDisplay.rate(latest?.sentPerSecond), icon: "arrow.up")
                }
            }
            .padding(24)
        }
        .task(id: host) { await history.poll(host, using: ssh) }
    }

    private var usageChart: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Recent Usage", systemImage: "chart.xyaxis.line").font(.headline)
            Chart {
                ForEach(history.samples) { sample in
                    if let cpu = sample.cpuUsage {
                        LineMark(x: .value("Time", sample.date), y: .value("Usage", cpu))
                            .foregroundStyle(by: .value("Series", "CPU"))
                    }
                    if let memory = sample.memoryUsage {
                        LineMark(x: .value("Time", sample.date), y: .value("Usage", memory))
                            .foregroundStyle(by: .value("Series", memoryTitle))
                    }
                }
            }
            .chartYScale(domain: 0...100)
            .chartYAxis {
                AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { value in
                    AxisGridLine()
                    AxisValueLabel { if let percent = value.as(Int.self) { Text("\(percent)%") } }
                }
            }
            .chartForegroundStyleScale(["CPU": Color.blue, memoryTitle: Color.teal])
            .frame(height: 210)
            .accessibilityLabel("Recent CPU and memory usage")
        }
        .workspaceCard()
    }

    private func metric(_ title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.callout)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .workspaceCard()
    }
}
