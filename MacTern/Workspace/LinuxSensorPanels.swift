import SwiftUI

struct LinuxSensorPanels: View {
    private struct Sample {
        let date: Date
        let temperatures: [String: Double]

        init(date: Date, devices: [LinuxSensorDevice]) {
            self.date = date
            temperatures = Dictionary(devices.compactMap { device in
                device.hottest.map { (device.id, $0.value) }
            }, uniquingKeysWith: max)
        }
    }

    let host: HostProfile
    let ssh: OpenSSH
    let history: MonitorHistory
    let interval: MonitorRefreshInterval

    @State private var samples: [Sample] = []
    @State private var devices: [LinuxSensorDevice] = []
    @State private var issue: String?
    @State private var selectedDeviceID: String?
    @State private var hoveredDate: Date?

    private let colors: [Color] = [.orange, .blue, .teal, .pink]

    private var temperatureDevices: [LinuxSensorDevice] { devices.filter { $0.hottest != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            temperaturePanel
            sensorsPanel
        }
        .task(id: interval) { await poll() }
    }

    private var temperaturePanel: some View {
        let options = temperatureDevices
        let visible = selectedDeviceID.flatMap { id in options.first { $0.id == id } }.map { [$0] }
            ?? Array(options.sorted { ($0.hottest?.value ?? -.infinity) > ($1.hottest?.value ?? -.infinity) }
                .prefix(colors.count))
        let hovered = hoveredDate.flatMap { date in samples.first { $0.date == date } }
        let readings = (hovered ?? samples.last)?.temperatures ?? [:]
        let hottest = visible.compactMap { device in readings[device.id].map { (device, $0) } }
            .max { $0.1 < $1.1 }

        return linuxPanel("Temperature", icon: "thermometer.medium", tint: .orange) {
            if visible.isEmpty {
                if samples.isEmpty {
                    ProgressView().controlSize(.small).accessibilityLabel("Collecting sensor readings…")
                } else {
                    Text("No temperature readings available").font(.callout).foregroundStyle(.secondary)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(hottest.map { LinuxSensorChannel.Kind.temperature.formatted($0.1) } ?? "—")
                        .font(.title.weight(.semibold).monospacedDigit())
                    if let hottest {
                        Text(verbatim: hottest.0.title)
                            .font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if let hovered {
                        Text(hovered.date, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("Last 2 Minutes").font(.caption).foregroundStyle(.secondary)
                    }
                }
                MonitorTrend(series: visible.map { device in samples.map { $0.temperatures[device.id] } },
                             dates: samples.map(\.date), tint: .orange, ceiling: nil, selectedDate: hovered?.date,
                             axisLabels: .temperature, seriesColors: colors) { date in
                    hoveredDate = date.flatMap(nearestSample(to:))?.date
                }
                .frame(height: 132)
                .accessibilityHidden(true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12, alignment: .leading)], spacing: 6) {
                    ForEach(visible.indices, id: \.self) { index in
                        let device = visible[index]
                        HStack(spacing: 5) {
                            Circle().fill(colors[index]).frame(width: 6, height: 6).accessibilityHidden(true)
                            Text(verbatim: device.title).lineLimit(1).truncationMode(.middle)
                            Text(readings[device.id].map(LinuxSensorChannel.Kind.temperature.formatted) ?? "—")
                                .monospacedDigit().fixedSize()
                        }
                        .font(.caption)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        } accessory: {
            if !options.isEmpty {
                Picker("Temperature Devices", selection: $selectedDeviceID) {
                    Text("Hottest Devices").tag(nil as String?)
                    ForEach(options) { device in
                        Text(verbatim: device.title).tag(Optional(device.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 230, alignment: .trailing)
            }
        }
    }

    private var sensorsPanel: some View {
        linuxPanel("Sensors", icon: "waveform.path", tint: .teal) {
            if let issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if samples.isEmpty {
                ProgressView().controlSize(.small).accessibilityLabel("Collecting sensor readings…")
            } else if devices.isEmpty {
                if issue == nil {
                    Text("No hardware sensors reported").font(.callout).foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { Divider().padding(.vertical, 3) }
                        sensorGroup(device)
                    }
                }
            }
        }
    }

    private func sensorGroup(_ device: LinuxSensorDevice) -> some View {
        DisclosureGroup {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                ForEach(device.channels) { channel in
                    GridRow(alignment: .firstTextBaseline) {
                        Text(verbatim: channel.name).lineLimit(1).truncationMode(.middle)
                        Text(channel.kind.formatted(channel.value)).monospacedDigit().gridColumnAlignment(.trailing)
                        sensorLimits(channel)
                        Spacer(minLength: 0)
                    }
                }
            }
            .font(.caption)
            .padding(.vertical, 6)
        } label: {
            HStack(spacing: 8) {
                Text(verbatim: device.name).font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
                if let location = device.location, !location.isEmpty, location != device.name {
                    Text(verbatim: location).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let channel = device.hottest ?? device.channels.first {
                    Text(channel.kind.formatted(channel.value)).monospacedDigit()
                }
                if device.channels.contains(where: \.alarm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).accessibilityLabel("Sensor Alarm")
                }
            }
            .font(.callout)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
    }

    private func sensorLimits(_ channel: LinuxSensorChannel) -> some View {
        HStack(spacing: 8) {
            if let minimum = channel.minimum {
                Text("Min \(channel.kind.formatted(minimum))")
            }
            if let maximum = channel.maximum {
                Text("Max \(channel.kind.formatted(maximum))")
            }
            if let critical = channel.critical {
                Text("Critical \(channel.kind.formatted(critical))")
            }
            if channel.alarm {
                Text("Sensor Alarm").foregroundStyle(.orange)
            }
        }
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func nearestSample(to date: Date) -> Sample? {
        let nearest = samples.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
        let tolerance = max(4, Double(interval.rawValue) * 0.75)
        return nearest.flatMap { abs($0.date.timeIntervalSince(date)) <= tolerance ? $0 : nil }
    }

    private func poll() async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let scheduled = clock.now.advanced(by: interval.duration)
            let hardware: [LinuxSensorDevice]
            do {
                hardware = try await LinuxSensorService.read(host, using: ssh)
                guard !Task.isCancelled else { return }
                issue = nil
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
                hardware = []
            }
            let now = Date()
            let gpus = history.samples.last.flatMap { sample in
                now.timeIntervalSince(sample.date) <= MonitorHistory.maximumSampleGap ? sample.linux?.gpus : nil
            } ?? []
            devices = hardware + LinuxSensorDevice.nvidia(gpus)
            samples.append(Sample(date: now, devices: devices))
            samples.removeAll { !(0...MonitorHistory.trendDuration).contains(now.timeIntervalSince($0.date)) }
            if let selectedDeviceID, issue == nil, !devices.contains(where: { $0.id == selectedDeviceID }) {
                self.selectedDeviceID = nil
            }
            // A slow sensor probe should not immediately queue another one.
            let next = max(scheduled, clock.now.advanced(by: .milliseconds(250)))
            do { try await clock.sleep(until: next) } catch { return }
        }
    }
}
