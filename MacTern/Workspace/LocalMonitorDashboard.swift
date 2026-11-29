import Charts
import CoreBluetooth
import SwiftUI

struct LocalMonitorDashboard: View {
    let history: MonitorHistory
    let traffic: MacTrafficHistory
    @Binding var refreshInterval: LocalMonitorRefreshInterval
    @State private var agents: [MonitorAgentUsage] = []
    @State private var bluetoothRequest: CBCentralManager?

    private var latest: MetricSample? { history.samples.last }
    private var mac: MacMetricsSample? { latest?.mac }
    private var readings: MacMetricsReading? { mac?.reading }
    private var recent: [MetricSample] { history.samples }
    private var columns: [GridItem] { [GridItem(.adaptive(minimum: 192, maximum: 340), spacing: 12, alignment: .top)] }
    private var wideColumns: [GridItem] { [GridItem(.adaptive(minimum: 232, maximum: 600), spacing: 12, alignment: .top)] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                header
                LazyVGrid(columns: columns, spacing: 12) {
                    cpuCard
                    memoryCard
                    gpuCard
                    neuralCard
                    diskCard
                    networkCard
                    batteryCard
                    systemCard
                }
                VStack(alignment: .leading, spacing: 9) {
                    sectionTitle("Device Status")
                    LazyVGrid(columns: wideColumns, spacing: 12) { deviceCards }
                }
                VStack(alignment: .leading, spacing: 9) {
                    sectionTitle("Resource Breakdown")
                    LazyVGrid(columns: wideColumns, spacing: 12) {
                        memoryComposition
                        appBreakdown(title: "Memory by App", icon: "square.grid.2x2", tint: .teal, power: false)
                        appBreakdown(title: "CPU Power by App", icon: "bolt", tint: .orange, power: true)
                    }
                }
                VStack(alignment: .leading, spacing: 9) {
                    sectionTitle("AI Agents")
                    if agents.isEmpty {
                        ProgressView("Reading local usage records…")
                            .controlSize(.small)
                    } else {
                        LazyVGrid(columns: wideColumns, spacing: 12) {
                            ForEach(agents) { agentCard($0) }
                        }
                    }
                }
            }
            .frame(maxWidth: 950)
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity)
        }
        .task {
            let reader = MonitorAgentReader()
            while !Task.isCancelled {
                let snapshot = await reader.read()
                guard !Task.isCancelled else { return }
                agents = snapshot
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Live Monitor")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if latest == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Collecting the first sample…")
            }
            Picker("Refresh Frequency", selection: $refreshInterval) {
                ForEach(LocalMonitorRefreshInterval.allCases, id: \.self) { interval in
                    Text(interval.duration, format: .units(allowed: [.seconds], width: .wide))
                        .tag(interval)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .help("How often the live Mac metrics are sampled.")
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private var cpuCard: some View {
        resource("CPU", icon: "cpu", tint: .blue, value: percent(latest?.cpuUsage),
                 caption: readings.map { String(localized: "\($0.cores) logical cores") },
                 fields: [
                    .init("User CPU", percent(mac?.cpuUser)), .init("System CPU", percent(mac?.cpuSystem)),
                    .init("Today’s Avg.", percent(history.cpuAverageToday))
                 ], series: [recent.map(\.cpuUsage)], ceiling: 100)
            .help("CPU average uses today’s samples collected while this page is open.")
    }

    private var memoryCard: some View {
        let memory = readings?.memory
        return resource("Memory", icon: "memorychip", tint: .teal, value: bytes(memory?.used),
                        caption: latest?.memoryTotal.map { String(localized: "\(bytes($0)) total") },
                        status: memoryPressure(memory?.pressure), fields: [
                            .init("App", bytes(memory?.apps)), .init("Wired", bytes(memory?.wired)),
                            .init("Compressed", bytes(memory?.compressed))
                        ], series: [recent.map(\.memoryUsage)], ceiling: 100)
    }

    private var gpuCard: some View {
        let gpu = readings?.gpu
        let values = recent.map { $0.mac?.reading.gpu?.active }
        return resource("GPU", icon: "square.3.layers.3d", tint: .purple, value: percent(gpu?.active),
                        caption: gpu?.name, fields: [
                            .init("GPU Memory", bytes(gpu?.memory)), .init("Avg.", percent(mean(values))),
                            .init("Peak", percent(values.compactMap { $0 }.max()))
                        ], series: [values], ceiling: 100)
            .help("Average and peak use the recent samples shown on the chart.")
    }

    private var neuralCard: some View {
        let neural = readings?.neural
        let values = recent.map { $0.mac?.reading.neural.active }
        let bandwidth = MetricDisplay.rate(neural?.memoryPerSecond)
        let activity = percent(neural?.active)
        return resource("Neural Engine", icon: "brain", tint: .indigo,
                        value: neural?.estimatedActivity == true ? "≈ \(activity)" : activity,
                        caption: readings?.neuralCores.map { String(localized: "\($0) cores") },
                        fields: [
                            .init(neural?.estimatedBandwidth == true ? "Est. Traffic" : "Memory Traffic",
                                  neural?.estimatedBandwidth == true ? "≈ \(bandwidth)" : bandwidth),
                            .init("Avg.", percent(mean(values))), .init("Peak", percent(values.compactMap { $0 }.max()))
                        ], series: [values], ceiling: 100)
            .help("Activity and memory traffic depend on the chip. Estimated activity uses time above the minimum voltage state. Average and peak cover the chart period.")
    }

    private var diskCard: some View {
        let free = latest.flatMap { sample in sample.diskTotal.flatMap { total in sample.diskUsed.map { total - $0 } } }
        return resource("Disk", icon: "internaldrive", tint: .orange, value: bytes(free),
                        caption: latest?.diskTotal.map { String(localized: "Free of \(bytes($0))") }, fields: [
                            .init("Read", MetricDisplay.rate(mac?.diskRead)), .init("Write", MetricDisplay.rate(mac?.diskWrite)),
                            .init("Written Today", bytes(traffic.totals(at: .now).diskToday))
                        ], series: [recent.map { $0.mac?.diskRead }, recent.map { $0.mac?.diskWrite }])
            .help("The solid line shows reads and the dashed line shows writes. Daily totals cover internal disk activity recorded by MacTern.")
    }

    private var networkCard: some View {
        let totals = traffic.totals(at: .now)
        return resource("Network", icon: "network", tint: .cyan, value: MetricDisplay.rate(mac?.download),
                        caption: String(localized: "Download"), fields: [
                            .init("Upload", MetricDisplay.rate(mac?.upload)), .init("Today", bytes(totals.networkToday)),
                            .init("Last 7 Days", bytes(totals.networkWeek))
                        ], series: [recent.map { $0.mac?.download }, recent.map { $0.mac?.upload }])
            .help("The solid line shows downloads and the dashed line shows uploads. Totals combine both directions on physical interfaces while MacTern is recording.")
    }

    private var batteryCard: some View {
        let battery = readings?.battery
        let status: String?
        if battery?.charging == true { status = String(localized: "Charging") }
        else if battery?.externalPower == true { status = String(localized: "AC Power") }
        else if battery?.externalPower == false { status = String(localized: "On Battery") }
        else if readings != nil, battery == nil { status = String(localized: "No internal battery") }
        else { status = nil }
        let level = percent(battery?.level)
        let caption = status.map { status in
            battery?.cycles.map { String(localized: "\(status) · \($0) cycles") } ?? status
        }
        return resource("Battery", icon: "battery.75percent", tint: .green, value: level,
                        caption: caption, fields: [
                            .init(battery?.charging == true ? "Until Full" : "Remaining",
                                  MetricDisplay.uptime(battery?.minutesRemaining.map { TimeInterval($0 * 60) })),
                            .init("Power Draw", watts(battery?.systemWatts)),
                            .init("Health", percent(battery?.health))
                        ], series: [recent.map { $0.mac?.reading.battery?.level }], ceiling: 100)
    }

    private var systemCard: some View {
        resource("System", icon: "gauge.with.dots.needle.50percent", tint: .blue,
                 value: MetricDisplay.uptime(latest?.uptime), caption: String(localized: "Uptime"), fields: [
                    .init("Thermal", thermal(readings?.thermal)),
                    .init("Load (1 min)", readings?.loadAverage.map { $0.formatted(.number.precision(.fractionLength(2))) } ?? "—"),
                    .init("Swap Used", bytes(readings?.memory?.swapUsed))
                 ], series: [recent.map { $0.mac?.reading.loadAverage }])
    }

    @ViewBuilder private var deviceCards: some View {
        let fans = readings?.fanSpeeds ?? []
        device("Fans", icon: "fan",
               value: fans.isEmpty ? readings?.fans.map { $0 == 0 ? String(localized: "Fanless") : "—" } ?? "—"
                   : fans.map { Int($0.rounded()).formatted() }.joined(separator: " / ") + " rpm",
               caption: readings?.fans.map { String(localized: "\($0) detected") })
        let sound = readings?.sound
        device("Sound", icon: sound?.muted == true ? "speaker.slash" : "speaker.wave.2",
               value: sound?.muted == true ? String(localized: "Muted") : percent(sound?.volume), caption: sound?.device)
        let bluetooth = readings?.bluetooth
        if CBManager.authorization == .notDetermined {
            deviceGroup("Bluetooth", icon: "wave.3.right") {
                Button("Enable Bluetooth Monitoring") {
                    bluetoothRequest = CBCentralManager(
                        delegate: nil, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false]
                    )
                }
                .controlSize(.small)
            }
        } else {
            device("Bluetooth", icon: "wave.3.right",
                   value: bluetooth.map { $0.enabled ? String(localized: "On") : String(localized: "Off") } ?? "—",
                   caption: bluetooth?.connected.map { String(localized: "\($0) connected") })
        }
    }

    private var memoryComposition: some View {
        let memory = readings?.memory
        let rows: [DistributionRow] = [
            .init("App", Double(memory?.apps ?? 0), tint: .teal), .init("Wired", Double(memory?.wired ?? 0), tint: .blue),
            .init("Compressed", Double(memory?.compressed ?? 0), tint: .indigo),
            .init("Cached", Double(memory?.cached ?? 0), tint: .gray),
            .init("Free", Double(memory?.free ?? 0), tint: .gray.opacity(0.35))
        ]
        return distribution("Memory by Type", icon: "chart.bar.xaxis", rows: rows,
                            total: latest?.memoryTotal.map { Double($0) }, empty: "Waiting for memory data",
                            format: { bytes(UInt64($0)) })
    }

    private func appBreakdown(title: LocalizedStringKey, icon: String, tint: Color, power: Bool) -> some View {
        let values = mac?.apps ?? []
        let key: KeyPath<MacAppMetric, Double> = power ? \.power : \.memory
        let named = values.filter { !$0.id.isEmpty && $0[keyPath: key] > 0 }.sorted {
            let lhs = $0[keyPath: key], rhs = $1[keyPath: key]
            return lhs == rhs ? $0.name < $1.name : lhs > rhs
        }
        let total = values.reduce(0) { $0 + $1[keyPath: key] }
        let top = named.prefix(4)
        let opacities = [1.0, 0.76, 0.57, 0.42]
        var rows = top.enumerated().map { index, app in
            DistributionRow(verbatim: app.name, app[keyPath: key], tint: tint.opacity(opacities[index]))
        }
        let other = max(0, total - top.reduce(0) { $0 + $1[keyPath: key] })
        if other > 0 { rows.append(.init("Other processes", other, tint: .gray.opacity(0.5))) }
        let available = power ? mac?.appPowerAvailable == true : !values.isEmpty
        return distribution(title, icon: icon, rows: rows, total: available ? total : nil,
                            empty: power ? "Process energy data unavailable" : "Waiting for process data",
                            format: { power ? watts($0) : bytes(UInt64($0)) })
            .help(power ? "Uses macOS CPU energy counters for processes that MacTern can read."
                        : "Uses physical memory footprint for processes that MacTern can read.")
    }

    private func agentCard(_ agent: MonitorAgentUsage) -> some View {
        monitorGroup(LocalizedStringKey(agent.name), icon: "terminal") {
            VStack(alignment: .leading, spacing: 9) {
                if let limit = agent.limits.first {
                    LabeledContent("Quota Remaining") {
                        Text("\(percent(limit.remaining)) · \(limitName(limit.windowMinutes))")
                            .fontWeight(.medium).monospacedDigit()
                    }
                    ProgressView(value: limit.remaining, total: 100).accessibilityHidden(true)
                    LabeledContent("Resets") {
                        Text(limit.reset, format: .dateTime.month(.abbreviated).day().hour().minute())
                    }
                    if agent.limits.count > 1 {
                        let second = agent.limits[1]
                        Text("\(limitName(second.windowMinutes)) · \(percent(second.remaining)) remaining")
                            .foregroundStyle(.secondary)
                            .help(second.reset.formatted(date: .abbreviated, time: .shortened))
                    }
                } else {
                    Text("Quota data unavailable").foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    field(.init("Today’s Sessions", agent.sessions?.formatted() ?? "—"))
                    field(.init("Today’s Tokens", agent.tokens?.formatted() ?? "—"))
                }
            }
            .font(.caption)
        }
        .help("Usage and quota snapshots come from local records written by the agent.")
    }

    private func resource(_ title: LocalizedStringKey, icon: String, tint: Color, value: String, caption: String?,
                          status: (String, Color)? = nil, fields: [DashboardField], series: [[Double?]],
                          ceiling: Double? = nil) -> some View {
        monitorGroup(title, icon: icon) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(value).font(.title.weight(.semibold).monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.58)
                        if let (text, color) = status {
                            Spacer(minLength: 0)
                            Text(text).font(.caption2.weight(.medium)).foregroundStyle(color)
                                .lineLimit(1).minimumScaleFactor(0.78)
                        }
                    }
                    Text(caption ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                MonitorTrend(series: series, dates: recent.map(\.date), tint: tint, ceiling: ceiling)
                    .frame(height: 30)
                    .accessibilityHidden(true)
                HStack(alignment: .top, spacing: 6) {
                    ForEach(Array(fields.enumerated()), id: \.offset) { _, item in field(item) }
                }
            }
        }
    }

    private func device(_ title: LocalizedStringKey, icon: String, value: String,
                        caption: String?) -> some View {
        deviceGroup(title, icon: icon) {
            VStack(alignment: .leading, spacing: 4) {
                Text(value).font(.headline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.65)
                Text(caption ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private func deviceGroup<Content: View>(_ title: LocalizedStringKey, icon: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        monitorGroup(title, icon: icon) {
            content().frame(minHeight: 34, alignment: .topLeading)
        }
    }

    private func monitorGroup<Content: View>(_ title: LocalizedStringKey, icon: String,
                                              @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
        } label: {
            Label(title, systemImage: icon).lineLimit(1)
        }
    }

    private func field(_ item: DashboardField) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.78)
            Text(item.value).font(.caption.weight(.medium).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.68)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func distribution(_ title: LocalizedStringKey, icon: String, rows: [DistributionRow],
                              total: Double?, empty: LocalizedStringKey, format: @escaping (Double) -> String) -> some View {
        monitorGroup(title, icon: icon) {
            VStack(alignment: .leading, spacing: 9) {
                if let total {
                    Text(format(total)).font(.title3.weight(.semibold).monospacedDigit())
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                Rectangle().fill(row.tint)
                                    .frame(width: total > 0 ? geometry.size.width * min(1, row.value / total) : 0)
                            }
                        }
                    }
                    .frame(height: 7)
                    .background(.quaternary)
                    .clipShape(Capsule())
                    .accessibilityHidden(true)
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 6) {
                            Circle().fill(row.tint).frame(width: 6, height: 6).accessibilityHidden(true)
                            row.label.lineLimit(1)
                            Spacer(minLength: 5)
                            Text(format(row.value)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                        }
                        .font(.caption)
                        .accessibilityElement(children: .combine)
                    }
                } else {
                    Text(empty).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func percent(_ value: Double?) -> String { MetricDisplay.percentage(value) }
    private func bytes(_ value: UInt64?) -> String { value.map(MetricDisplay.bytes) ?? "—" }

    private func watts(_ value: Double?) -> String {
        guard let value else { return "—" }
        if value < 1 {
            return String(localized: "\((value * 1000).formatted(.number.precision(.fractionLength(0)))) mW")
        }
        return String(localized: "\(value.formatted(.number.precision(.fractionLength(1)))) W")
    }

    private func mean(_ values: [Double?]) -> Double? {
        let values = values.compactMap { $0 }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    private func memoryPressure(_ pressure: Int32?) -> (String, Color)? {
        switch pressure {
        case 1: (String(localized: "Normal"), .green)
        case 2: (String(localized: "Warning"), .orange)
        case 4: (String(localized: "Critical"), .red)
        default: nil
        }
    }

    private func thermal(_ state: ProcessInfo.ThermalState?) -> String {
        switch state {
        case .nominal: String(localized: "Normal")
        case .fair: String(localized: "Elevated")
        case .serious: String(localized: "High")
        case .critical: String(localized: "Critical")
        default: "—"
        }
    }

    private func limitName(_ minutes: Int?) -> String {
        if let minutes, minutes >= 10_080 { return String(localized: "Weekly") }
        if let minutes, minutes > 0, minutes % 60 == 0 { return String(localized: "\(minutes / 60) hr") }
        return String(localized: "Current Window")
    }
}

private struct DashboardField {
    let label: LocalizedStringKey
    let value: String
    init(_ label: LocalizedStringKey, _ value: String) {
        self.label = label
        self.value = value
    }
}

private struct DistributionRow {
    let label: Text
    let value: Double
    let tint: Color

    init(_ label: LocalizedStringKey, _ value: Double, tint: Color) {
        self.label = Text(label)
        self.value = value
        self.tint = tint
    }

    init(verbatim label: String, _ value: Double, tint: Color) {
        self.label = Text(verbatim: label)
        self.value = value
        self.tint = tint
    }
}

private struct MonitorTrend: View {
    let series: [[Double?]]
    let dates: [Date]
    let tint: Color
    let ceiling: Double?

    private struct Sample: Identifiable {
        let date: Date
        let value: Double
        let segment: Int

        var id: Date { date }
    }

    var body: some View {
        let latest = dates.last ?? .distantPast
        let maximum = max(1, ceiling ?? series.flatMap { $0 }.compactMap { $0 }.filter(\.isFinite).max() ?? 0)

        Chart {
            ForEach(Array(series.enumerated()), id: \.offset) { index, values in
                let color = index == 0 ? tint : tint.opacity(0.65)
                let points = samples(in: values)
                ForEach(points) { point in
                    LineMark(
                        x: .value("Time", point.date),
                        y: .value("Usage", point.value),
                        series: .value("Series", "\(index)-\(point.segment)")
                    )
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: index == 0 ? [] : [3, 2]))
                }
                if let point = points.last, point.date == latest {
                    PointMark(x: .value("Time", point.date), y: .value("Usage", point.value))
                        .foregroundStyle(color)
                        .symbolSize(10)
                }
            }
        }
        .chartXScale(domain: latest.addingTimeInterval(-MonitorHistory.trendDuration)...latest,
                     range: .plotDimension(padding: 2))
        .chartYScale(domain: 0...maximum, range: .plotDimension(padding: 2))
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: [0, maximum / 2, maximum]) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
            }
        }
    }

    private func samples(in values: [Double?]) -> [Sample] {
        var previous: Date?
        var segment = 0
        return zip(dates, values).compactMap { date, value in
            guard let value, value.isFinite else {
                previous = nil
                return nil
            }
            if previous.map({ date.timeIntervalSince($0) > MonitorHistory.maximumSampleGap }) ?? true { segment += 1 }
            previous = date
            return Sample(date: date, value: value, segment: segment)
        }
    }
}
