import Charts
import SwiftUI

struct LocalMonitorDashboard: View {
    private enum MemoryChart {
        case trend, composition
    }

    let history: MonitorHistory
    let traffic: MacTrafficHistory
    @Binding var refreshInterval: LocalMonitorRefreshInterval
    @State private var memoryChart: MemoryChart = .trend

    private var latest: MetricSample? { history.samples.last }
    private var mac: MacMetricsSample? { latest?.mac }
    private var readings: MacMetricsReading? { mac?.reading }
    private var recent: [MetricSample] { history.samples }
    private var columns: [GridItem] { [GridItem(.adaptive(minimum: 192, maximum: 340), spacing: 12, alignment: .top)] }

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
                    fanCard
                }
            }
            .frame(maxWidth: 950)
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity)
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

    private var cpuCard: some View {
        let load = readings?.loadAverage?.formatted(.number.precision(.fractionLength(2))) ?? "—"
        return resource("CPU", icon: "cpu", tint: .blue, value: percent(latest?.cpuUsage),
                        caption: readings.map { String(localized: "\($0.cores) logical cores") },
                        fields: [
                            .init("User CPU", percent(mac?.cpuUser)), .init("System CPU", percent(mac?.cpuSystem)),
                            .init("Load (1 min)", load)
                        ], series: [recent.map(\.cpuUsage)], ceiling: 100)
    }

    private var memoryCard: some View {
        let memory = readings?.memory
        return monitorGroup("Memory", icon: "memorychip") {
            VStack(alignment: .leading, spacing: 8) {
                resourceSummary(value: bytes(memory?.used),
                                caption: latest?.memoryTotal.map { String(localized: "\(bytes($0)) total") },
                                status: memoryPressure(memory?.pressure))
                switch memoryChart {
                case .trend:
                    resourceTrend(tint: .teal, fields: [
                        .init("App", bytes(memory?.apps)), .init("Wired", bytes(memory?.wired)),
                        .init("Compressed", bytes(memory?.compressed))
                    ], series: [recent.map(\.memoryUsage)], ceiling: 100)
                case .composition:
                    memoryComposition
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Picker("Memory Chart", selection: $memoryChart) {
                Text("Trend").tag(MemoryChart.trend)
                Text("Composition").tag(MemoryChart.composition)
            }
            .pickerStyle(.segmented)
            .controlSize(.mini)
            .labelsHidden()
            .fixedSize()
            .padding(.trailing, 10)
        }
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
        let activities = recent.map { $0.mac?.reading.neural.activity }
        let source = activities.compactMap { $0?.source }.last
        let values = activities.map { $0?.source == source ? $0?.percentage : nil }
        let bandwidth = MetricDisplay.rate(neural?.memoryPerSecond)
        let cores = readings?.neuralCores.map { String(localized: "\($0) cores") }
        func activityText(_ value: Double?) -> String {
            guard let value else { return "—" }
            let formatted = percent(value)
            return source?.isEstimate == true ? "≈ \(formatted)" : formatted
        }
        return resource("Neural Engine", icon: "brain", tint: .indigo,
                        value: activityText(neural?.activity?.percentage), caption: cores,
                        fields: [
                            .init(neural?.estimatedBandwidth == true ? "Est. Traffic" : "Memory Traffic",
                                  neural?.estimatedBandwidth == true ? "≈ \(bandwidth)" : bandwidth),
                            .init("Avg.", activityText(mean(values))), .init("Peak", activityText(values.compactMap { $0 }.max()))
                        ], series: [values], ceiling: 100)
            .help("Activity and memory traffic depend on the chip. When interconnect data is used, activity is estimated from the share of time the Neural Engine interconnect requests a voltage above its minimum. Average and peak use recent samples from the same source.")
    }

    private var diskCard: some View {
        let free = latest.flatMap { sample in sample.diskTotal.flatMap { total in sample.diskUsed.map { total - $0 } } }
        return resource("Disk", icon: "internaldrive", tint: .orange, value: bytes(free),
                        caption: latest?.diskTotal.map { String(localized: "Free of \(bytes($0))") }, fields: [
                            .init("Read", MetricDisplay.rate(mac?.diskRead)), .init("Write", MetricDisplay.rate(mac?.diskWrite))
                        ], series: [recent.map { $0.mac?.diskRead }, recent.map { $0.mac?.diskWrite }])
            .help("The solid line shows reads and the dashed line shows writes.")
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
        let state = readings?.battery ?? .unavailable
        let battery = state.reading
        let level: String
        let series: [[Double?]]
        if case .absent = state {
            level = String(localized: "No internal battery")
            series = []
        } else {
            level = percent(battery?.level)
            series = [recent.map { $0.mac?.reading.battery.reading?.level }]
        }
        let status: String?
        if battery?.charging == true { status = String(localized: "Charging") }
        else if battery?.externalPower == true { status = String(localized: "AC Power") }
        else if battery?.externalPower == false { status = String(localized: "On Battery") }
        else { status = nil }
        let caption = status.map { status in
            battery?.cycles.map { String(localized: "\(status) · \($0) cycles") } ?? status
        }
        return resource("Battery", icon: "battery.75percent", tint: .green, value: level,
                        caption: caption, fields: [
                            .init("Power Draw", watts(battery?.systemWatts)),
                            .init("Health", percent(battery?.health))
                        ], series: series, ceiling: 100)
    }

    private var fanCard: some View {
        let fans = readings?.fanSpeeds
        let isFanless = fans?.isEmpty == true
        let fastestSpeeds = recent.map { sample -> Double? in
            guard let speeds = sample.mac?.reading.fanSpeeds, speeds.allSatisfy({ $0 != nil }) else { return nil }
            return speeds.compactMap { $0 }.max()
        }
        func rpm(_ speeds: [Double?]) -> String {
            guard speeds.contains(where: { $0 != nil }) else { return "—" }
            let values = speeds.map { $0.map { Int($0.rounded()).formatted() } ?? "—" }.joined(separator: " / ")
            return String(localized: "\(values) RPM")
        }
        let value = isFanless ? String(localized: "Fanless") : rpm(fans ?? [])
        return resource("Fans", icon: "fan", tint: .mint, value: value,
                        caption: fans.map { String(localized: "\($0.count) detected") },
                        fields: [
                            .init("Avg.", rpm([mean(fastestSpeeds)])),
                            .init("Peak", rpm([fastestSpeeds.compactMap { $0 }.max()]))
                        ], series: isFanless ? [] : [fastestSpeeds])
            .help("The trend, average and peak use the fastest fan in each sample.")
    }

    @ViewBuilder private var memoryComposition: some View {
        if let memory = readings?.memory, let total = latest?.memoryTotal, total > 0 {
            let rows: [DistributionRow] = [
                .init("App", memory.apps, tint: .teal),
                .init("Wired", memory.wired, tint: .blue),
                .init("Compressed", memory.compressed, tint: .indigo),
                .init("Cached", memory.cached, tint: .gray),
                .init("Free", memory.free, tint: .gray.opacity(0.35))
            ]
            let ring = ZStack {
                Chart {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        if row.value > 0 {
                            SectorMark(angle: .value("Memory", Double(row.value)), innerRadius: .ratio(0.7))
                                .foregroundStyle(row.tint)
                        }
                    }
                }
                .accessibilityHidden(true)
                VStack(spacing: 1) {
                    Text(percent(latest?.memoryUsage)).font(.caption.weight(.semibold)).monospacedDigit()
                    Text("In Use").font(.caption2).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            .frame(width: 56, height: 56)
            let legend = memoryLegend(rows)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ring
                    legend.fixedSize(horizontal: true, vertical: false)
                }
                VStack(spacing: 8) {
                    ring
                    legend
                }
            }
        } else {
            Text("Waiting for memory data").font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        }
    }

    private func resource(_ title: LocalizedStringKey, icon: String, tint: Color, value: String, caption: String?,
                          status: (String, Color)? = nil, fields: [DashboardField], series: [[Double?]],
                          ceiling: Double? = nil) -> some View {
        monitorGroup(title, icon: icon) {
            VStack(alignment: .leading, spacing: 8) {
                resourceSummary(value: value, caption: caption, status: status)
                resourceTrend(tint: tint, fields: fields, series: series, ceiling: ceiling)
            }
        }
    }

    private func resourceSummary(value: String, caption: String?, status: (String, Color)?) -> some View {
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
    }

    @ViewBuilder private func resourceTrend(tint: Color, fields: [DashboardField], series: [[Double?]],
                                            ceiling: Double?) -> some View {
        Group {
            if series.isEmpty {
                Color.clear
            } else {
                MonitorTrend(series: series, dates: recent.map(\.date), tint: tint, ceiling: ceiling)
            }
        }
        .frame(height: 30)
        .accessibilityHidden(true)
        HStack(alignment: .top, spacing: 6) {
            ForEach(Array(fields.enumerated()), id: \.offset) { _, item in field(item) }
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

    private func memoryLegend(_ rows: [DistributionRow]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 4) {
                    Circle().fill(row.tint).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(row.label).lineLimit(1)
                    Spacer(minLength: 5)
                    Text(bytes(row.value)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                .font(.caption2)
                .accessibilityElement(children: .combine)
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
    let label: LocalizedStringKey
    let value: UInt64
    let tint: Color

    init(_ label: LocalizedStringKey, _ value: UInt64, tint: Color) {
        self.label = label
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
