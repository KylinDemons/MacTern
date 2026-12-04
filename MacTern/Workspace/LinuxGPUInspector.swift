import SwiftUI

struct LinuxGPUInspector: View {
    let host: HostProfile
    let ssh: OpenSSH
    let history: MonitorHistory
    let interval: MonitorRefreshInterval
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?

    private var devices: [LinuxGPU] {
        (history.samples.last?.linux?.gpus ?? []).sorted {
            if $0.index == $1.index { return $0.id < $1.id }
            return $0.index < $1.index
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if selectedID != nil {
                    WorkspaceControlGroup {
                        HStack(spacing: 8) {
                            Button { selectedID = nil } label: {
                                Label("All GPUs", systemImage: "chevron.backward").labelStyle(.iconOnly)
                            }
                            .workspaceButtonStyle()
                            .help("All GPUs")
                            if let current = devices.first(where: { $0.id == selectedID }) {
                                Menu {
                                    Picker("GPU Devices", selection: $selectedID) {
                                        ForEach(devices) { Text(verbatim: $0.label).tag(Optional($0.id)) }
                                    }
                                    .pickerStyle(.inline)
                                } label: {
                                    Text(verbatim: current.label).lineLimit(1)
                                }
                                .menuStyle(.button)
                                .workspaceButtonStyle()
                            }
                        }
                    }
                } else {
                    Label("GPU Devices", systemImage: "square.3.layers.3d")
                        .font(.title3.weight(.semibold))
                }
                Spacer()
                Button("Done") { dismiss() }
                    .workspaceButtonStyle()
                    .keyboardShortcut(.cancelAction)
            }
            if let issue = history.issue {
                Label(issue, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.secondary)
            }
            if let selectedID, let device = devices.first(where: { $0.id == selectedID }) {
                ScrollView {
                    LinuxGPUDetail(device: device, history: history, host: host, ssh: ssh, interval: interval)
                        .id(selectedID)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if selectedID != nil || devices.isEmpty {
                ContentUnavailableView("GPU data unavailable", systemImage: "square.3.layers.3d")
            } else {
                let summary = LinuxGPUSummary(devices: devices)
                Text(verbatim: summary.models).font(.subheadline).foregroundStyle(.secondary)
                deviceList
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 568, height: 416, alignment: .topLeading)
    }

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Device").frame(maxWidth: .infinity, alignment: .leading)
                Text("Utilization").frame(width: 58, alignment: .trailing)
                Text("VRAM Used / Total").frame(width: 142, alignment: .trailing)
                Text("Temperature").frame(width: 65, alignment: .trailing)
                Color.clear.frame(width: 8, height: 1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(devices) { gpu in
                        Button { selectedID = gpu.id } label: {
                            HStack(spacing: 10) {
                                Text(verbatim: gpu.label)
                                    .lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                VStack(alignment: .trailing, spacing: 3) {
                                    Text(MetricDisplay.percentage(gpu.utilization))
                                    if let value = gpu.utilization {
                                        ProgressView(value: value, total: 100).tint(.purple).controlSize(.mini)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .frame(width: 58, alignment: .trailing)
                                Text(gpu.memoryDescription).frame(width: 142, alignment: .trailing)
                                Text(gpu.temperatureDescription).frame(width: 65, alignment: .trailing)
                                Image(systemName: "chevron.forward")
                                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                                    .frame(width: 8)
                            }
                            .font(.callout.monospacedDigit())
                            .padding(.horizontal, 10)
                            .frame(height: 37)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(gpu.label)
                        Divider()
                    }
                }
            }
        }
    }
}

private struct LinuxGPUDetail: View {
    let device: LinuxGPU
    let history: MonitorHistory
    let host: HostProfile
    let ssh: OpenSSH
    let interval: MonitorRefreshInterval
    @State private var processes: [LinuxGPUProcess]?
    @State private var processIssue: String?
    @State private var hoverDate: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let samples = history.samples
            let selected = hoverDate.flatMap { date in samples.first { $0.date == date } }
            let gpu = selected?.linux?.gpus.first { $0.id == device.id } ?? device
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Utilization")
                    Text(MetricDisplay.percentage(gpu.utilization)).font(.title2.weight(.semibold).monospacedDigit())
                    Spacer()
                    if let selected {
                        Text(selected.date, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("Last 2 Minutes").font(.caption).foregroundStyle(.secondary)
                    }
                }
                MonitorTrend(series: [samples.map { $0.linux?.gpus.first { $0.id == device.id }?.utilization }],
                             dates: samples.map(\.date), tint: .purple, ceiling: 100, selectedDate: selected?.date) { date in
                    hoverDate = date.flatMap { target in
                        let nearest = samples.min { abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target)) }
                        guard let nearest, abs(nearest.date.timeIntervalSince(target)) <= Double(interval.rawValue),
                              nearest.linux?.gpus.contains(where: { $0.id == device.id }) == true else { return nil }
                        return nearest.date
                    }
                }
                .frame(height: 52)
            }
            .workspaceCard()
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                GridRow { Text("VRAM Used / Total"); Text(gpu.memoryDescription) }
                GridRow { Text("Temperature"); Text(gpu.temperatureDescription) }
                GridRow { Text("Power Draw / Limit"); Text(gpu.powerDescription) }
                GridRow { Text("Vendor"); Text(verbatim: gpu.vendor.rawValue) }
            }
            .font(.callout.monospacedDigit())
            if device.vendor == .nvidia {
                Divider()
                Text("GPU Processes").font(.headline)
                if let processIssue {
                    Text(processIssue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else if let processes {
                    if processes.isEmpty {
                        Text("No GPU processes reported").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(Array(processes.enumerated()), id: \.offset) { _, process in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: "PID \(process.pid)")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(minWidth: 80, alignment: .leading)
                            Text(verbatim: process.user ?? "—")
                                .lineLimit(1).truncationMode(.middle)
                                .frame(width: 112, alignment: .leading)
                                .accessibilityLabel("User")
                                .accessibilityValue(Text(verbatim: process.user ?? "—"))
                                .help(process.user ?? "—")
                            Text(verbatim: process.name).lineLimit(1).truncationMode(.middle).help(process.name)
                            Spacer(minLength: 0)
                            Text(process.memory.map(MetricDisplay.bytes) ?? "—").monospacedDigit()
                        }
                        .font(.callout)
                        .textSelection(.enabled)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .task(id: interval) {
            guard device.vendor == .nvidia else { return }
            while !Task.isCancelled {
                do {
                    let snapshot = try await LinuxGPUProcess.read(deviceID: device.id, host: host, ssh: ssh)
                    try Task.checkCancellation()
                    processes = snapshot
                    processIssue = nil
                } catch {
                    if Task.isCancelled { return }
                    processIssue = error.localizedDescription
                }
                do { try await Task.sleep(for: interval.duration) } catch { return }
            }
        }
    }
}

private extension LinuxGPU {
    var memoryDescription: String {
        [memoryUsed, memoryTotal].map { $0.map(MetricDisplay.bytes) ?? "—" }.joined(separator: " / ")
    }
    var temperatureDescription: String {
        temperature.map { "\($0.formatted(.number.precision(.fractionLength(0...1)))) °C" } ?? "—"
    }
    var powerDescription: String {
        [powerDraw, powerLimit].map { value in
            value.map { "\($0.formatted(.number.precision(.fractionLength(0...1)))) W" } ?? "—"
        }.joined(separator: " / ")
    }
}
