import SwiftUI

struct MonitorWorkspace: View {
    private struct PollingConfiguration: Equatable {
        let interval: MonitorRefreshInterval
        let coreSamplingID: UUID?
    }

    let host: HostProfile
    let ssh: OpenSSH
    let history: MonitorHistory
    let platform: SSHPlatform
    @AppStorage("sshMonitorRefreshInterval") private var refreshInterval = MonitorRefreshInterval.fiveSeconds

    @State private var showsGPUDetails = false
    @State private var coreSamplingID: UUID?

    var body: some View {
        let configuration = PollingConfiguration(interval: refreshInterval, coreSamplingID: coreSamplingID)
        let source: MonitorDashboard.Source = platform == .linux
            ? .linux(coreSamplingID: $coreSamplingID, showGPUDetails: { showsGPUDetails = true },
                     sensors: LinuxSensorPanels(host: host, ssh: ssh, history: history, interval: refreshInterval))
            : .ssh
        MonitorDashboard(history: history, source: source, refreshInterval: $refreshInterval)
            .task(id: configuration) {
                await history.poll(host, using: ssh, interval: configuration.interval.duration,
                                   coreSamplingID: configuration.coreSamplingID, platform: platform)
            }
            .sheet(isPresented: $showsGPUDetails) {
                LinuxGPUInspector(host: host, ssh: ssh, history: history, interval: refreshInterval)
            }
    }
}

struct LinuxMonitorHelpButton: View {
    private let title: LocalizedStringResource = "Monitor Data Sources"

    private let groups: [(LocalizedStringResource, String)] = [
        ("Common Tools", "sh, awk, readlink, timeout"),
        ("CPU", "/proc/stat"),
        ("Memory and Swap", "/proc/meminfo"),
        ("Uptime and Load", "/proc/uptime, /proc/loadavg\n/proc/sys/kernel/random/boot_id"),
        ("Mount Points", "df -Pkl, df -Pk /, /proc/self/mountinfo\n/sys/block, /sys/fs/btrfs"),
        ("Block Devices", "/proc/diskstats, /sys/block"),
        ("Network Interfaces", "/proc/net/dev\n/proc/net/route, /proc/net/ipv6_route"),
        ("NVIDIA GPU", "nvidia-smi --query-gpu"),
        ("NVIDIA GPU Processes", "nvidia-smi -q -x, ps -q"),
        ("AMD GPU", "/sys/class/drm"),
        ("Intel GPU", "/sys/class/drm, /sys/bus/event_source/devices\nperf stat, tr, sleep (i915)"),
        ("ARM Mali GPU", "/sys/class/drm, /sys/class/devfreq\n/sys/class/misc/mali[0-9]*"),
        ("Temperature and Sensors", "sensors -u\n/sys/class/hwmon, /sys/class/thermal")
    ]

    var body: some View {
        SSHCommandHelpButton(title: title) {
            SSHCommandHelpSheet(
                title: title,
                groups: groups,
                note: "For missing readings, check the corresponding tools, drivers, and SSH account permissions.",
                width: 550
            )
        }
    }
}

extension MonitorDashboard {
    var sshDashboard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if recent.contains(where: { $0.cpuUsage != nil }) {
                linuxPanel("CPU", icon: "cpu", tint: .blue) {
                    linuxReading(percent(displayed?.cpuUsage), caption: nil)
                    linuxTrend("cpu", tint: .blue, series: [recent.map(\.cpuUsage)], axisLabels: .percent)
                }
            }
            if recent.contains(where: { $0.memoryTotal != nil }) {
                linuxPanel("Memory", icon: "memorychip", tint: .teal) {
                    linuxReading(bytes(displayed?.memoryUsed), caption: displayed?.memoryTotal.map {
                        String(localized: "\(MetricDisplay.bytes($0)) total")
                    })
                    linuxCapacityBar("In Use", percentage: displayed?.memoryUsage, tint: .teal)
                    linuxTrend("memory", tint: .teal, series: [recent.map(\.memoryUsage)], axisLabels: .percent)
                }
            }
            if recent.contains(where: { $0.diskTotal != nil }) {
                linuxPanel("System Disk", icon: "internaldrive", tint: .orange) {
                    linuxReading(bytes(displayed?.diskUsed), caption: displayed?.diskTotal.map {
                        String(localized: "\(MetricDisplay.bytes($0)) total")
                    })
                    linuxCapacityBar("In Use", percentage: MetricReading.percentage(displayed?.diskUsed,
                                                                                   of: displayed?.diskTotal), tint: .orange)
                }
            }
            if recent.contains(where: { $0.download != nil || $0.upload != nil }) {
                linuxPanel("Network", icon: "network", tint: .blue) {
                    linuxFields([.init("Download", MetricDisplay.rate(displayed?.download)),
                                 .init("Upload", MetricDisplay.rate(displayed?.upload))])
                    linuxTrend("network", tint: .blue, series: [recent.map(\.download), recent.map(\.upload)])
                    linuxTrendKey("Download", "Upload", tint: .blue)
                }
            }
            if recent.contains(where: { $0.uptime != nil }) {
                linuxPanel("Uptime", icon: "clock", tint: .indigo) {
                    linuxReading(displayed?.uptime.map(MetricDisplay.uptime) ?? "—", caption: nil)
                }
            }
        }
    }

    func linuxDashboard(wide: Bool, coreSamplingID: Binding<UUID?>, showGPUDetails: @escaping () -> Void,
                        sensors: LinuxSensorPanels) -> some View {
        let row = wide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))

        return VStack(alignment: .leading, spacing: 14) {
            linuxCPUCard(wide: wide, coreSamplingID: coreSamplingID)
            row {
                linuxMemoryCard
                if recent.last?.linux?.gpus.isEmpty == false {
                    linuxGPUCard(open: showGPUDetails)
                }
            }
            row {
                linuxDiskCard
                linuxNetworkCard
            }
            linuxUptimeCard(wide: wide)
            sensors
        }
    }

    private func linuxCPUCard(wide: Bool, coreSamplingID: Binding<UUID?>) -> some View {
        let samplingID = coreSamplingID.wrappedValue
        let showsCoreUsage = samplingID != nil
        let coreSample = linux.flatMap { showsCoreUsage && $0.coreSamplingID == samplingID ? $0 : nil }
        let cores = coreSample?.cores ?? []
        let busiest = cores.filter { ($0.usage ?? 0) > 0 }.max { ($0.usage ?? 0) < ($1.usage ?? 0) }
        let layout = wide
            ? AnyLayout(HStackLayout(alignment: .center, spacing: 22))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))

        return linuxPanel("CPU", icon: "cpu", tint: .blue) {
            layout {
                VStack(alignment: .leading, spacing: 10) {
                    linuxReading(percent(displayed?.cpuUsage),
                                 caption: cores.isEmpty ? nil : String(localized: "\(cores.count) logical cores"))
                    let fields: [DashboardField] = [
                        .init("User CPU", percent(linux?.cpuUser)),
                        .init("System CPU", percent(linux?.cpuSystem))
                    ]
                    linuxFields(showsCoreUsage
                        ? fields + [.init("Busiest Core", busiest.map { "#\($0.indexInTier) · \(percent($0.usage))" } ?? "—")]
                        : fields)
                }
                .frame(width: wide ? 266 : nil, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("CPU Usage").fontWeight(.medium)
                        Spacer(minLength: 8)
                        Text("Last 2 Minutes")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    linuxTrend("cpu", tint: .blue, series: [recent.map(\.cpuUsage)], axisLabels: .percent)
                }
            }
            Divider()
            HStack(spacing: 8) {
                Text("Logical Core Usage")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                let title: LocalizedStringKey = showsCoreUsage ? "Collapse" : "Expand"
                let action: LocalizedStringKey = showsCoreUsage ? "Collapse Logical Core Usage" : "Expand Logical Core Usage"
                Button {
                    coreSamplingID.wrappedValue = showsCoreUsage ? nil : UUID()
                } label: {
                    Label(title, systemImage: showsCoreUsage ? "chevron.up" : "chevron.down")
                        .imageScale(.small)
                }
                .workspaceButtonStyle()
                .controlSize(.small)
                .accessibilityLabel(Text(action))
            }
            if showsCoreUsage {
                if cores.isEmpty {
                    let waitingForSample = coreSample == nil && hoveredSample == nil
                    let message: LocalizedStringKey = waitingForSample ? "Waiting for CPU data" : "Per-core data unavailable"
                    Text(message)
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 6)], spacing: 6) {
                        ForEach(cores, id: \.indexInTier) { core in
                            LinuxCoreTile(core: core, highlighted: busiest?.indexInTier == core.indexInTier)
                                .accessibilityLabel(coreCaption(core))
                        }
                    }
                }
            }
        }
    }

    private var linuxMemoryCard: some View {
        linuxPanel("Memory", icon: "memorychip", tint: .teal) {
            linuxReading(bytes(displayed?.memoryUsed),
                         caption: displayed?.memoryTotal.map { String(localized: "\(bytes($0)) total") })
            linuxCapacityBar("In Use", percentage: displayed?.memoryUsage, tint: .teal)
            linuxTrend("memory", tint: .teal, series: [recent.map(\.memoryUsage)], axisLabels: .percent)
            linuxFields([
                .init("Available Memory", bytes(linux?.memory.available)),
                .init("Cached", bytes(linux?.memory.cached)),
                .init("Swap Used", bytes(linux?.memory.swapUsed))
            ])
        }
    }

    private func linuxGPUCard(open: @escaping () -> Void) -> some View {
        let summary = LinuxGPUSummary(devices: linux?.gpus ?? [])
        let caption = summary.busiest.map { busiest in
            let sharesIndex = summary.devices.contains { $0.index == busiest.index && $0.id != busiest.id }
            let description = sharesIndex ? busiest.name : summary.models
            return String(localized: "Busiest #\(busiest.index) · \(percent(busiest.utilization)) · \(description)")
        } ?? summary.models
        let values = recent.map { LinuxGPUSummary(devices: $0.linux?.gpus ?? []).average }
        let used = summary.total(\.memoryUsed)
        let total = summary.total(\.memoryTotal)

        return linuxPanel("GPU", icon: "square.3.layers.3d", tint: .purple) {
            linuxReading(percent(summary.average), caption: caption, label: "Avg. Load")
                .help("The host average requires a utilization reading from every detected GPU.")
            linuxCapacityBar("VRAM Used", percentage: MetricReading.percentage(used, of: total), tint: .purple)
                .help("Includes GPUs that report dedicated video memory.")
            linuxTrend("gpu", tint: .purple, series: [values], axisLabels: .percent)
                .help("Shows the average utilization across all GPUs at each sample.")
            linuxFields([
                .init("VRAM Used", bytes(used)),
                .init("Total VRAM", bytes(total))
            ])
        } accessory: {
            Button(action: open) {
                HStack(spacing: 4) {
                    Text("Details")
                    Image(systemName: "chevron.forward").imageScale(.small)
                }
            }
            .workspaceButtonStyle()
            .controlSize(.small)
            .accessibilityLabel("GPU Details")
        }
    }

    private var linuxDiskCard: some View {
        let ids = (recent.last?.linux?.disks.keys.map { $0 } ?? []).sorted {
            $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
        let mounts = ids.filter(\.isMount)
        let devices = ids.filter { !$0.isMount }
        let selection = [selectedLinuxDiskID, .mount("/")].compactMap { $0 }.first(where: ids.contains)
            ?? mounts.first ?? devices.first
        let disk = selection.flatMap { linux?.disks[$0] }
        let series = recent.map { sample in selection.flatMap { sample.linux?.disks[$0] } }

        return linuxPanel("Disk", icon: "internaldrive", tint: .orange) {
            if selection?.isMount == false {
                linuxReading(bytes(disk?.space?.total), caption: String(localized: "Capacity"))
                linuxTrendKey("Read", "Write", tint: .orange)
                linuxTrend("disk", tint: .orange, series: [series.map { $0?.read }, series.map { $0?.write }])
                linuxFields([.init("Read", MetricDisplay.rate(disk?.read)),
                             .init("Write", MetricDisplay.rate(disk?.write))])
            } else {
                linuxMountDetails(disk, series: series)
            }
        } accessory: {
            if let selection {
                Picker("Disk or Mount Point", selection: Binding(get: { selection }, set: { selectedLinuxDiskID = $0 })) {
                    if !mounts.isEmpty {
                        Section("Mounted Filesystems") {
                            ForEach(mounts, id: \.self) { Text(verbatim: $0.label).tag($0) }
                        }
                    }
                    if !devices.isEmpty {
                        Section("Block Devices") {
                            ForEach(devices, id: \.self) { Text(verbatim: $0.label).tag($0) }
                        }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 170, alignment: .trailing)
            }
        }
    }

    @ViewBuilder private func linuxMountDetails(_ disk: LinuxDiskSample?, series: [LinuxDiskSample?]) -> some View {
        let available = LinuxDiskSample.availableSpacePercentages(in: series)
        let physicalDisks = disk?.mount?.physicalDisks ?? []

        linuxReading(bytes(disk?.space?.used),
                     caption: disk?.space.map { String(localized: "Used · \(bytes($0.total)) total") })
        HStack {
            linuxLineLabel("Available Space", tint: .orange, dash: [])
            Spacer(minLength: 8)
            Text("Last 2 Minutes")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("Available space as a percentage of total filesystem capacity.")
        linuxTrend("disk", tint: .orange, series: [available], axisLabels: .percent)
        HStack(alignment: .top, spacing: 8) {
            linuxField(.init("In Use", percent(MetricReading.percentage(disk?.space?.used, of: disk?.space?.total))))
                .frame(maxWidth: 66)
            linuxField(.init("Filesystem Type", disk?.mount?.format ?? "—"))
                .frame(maxWidth: 94)
            linuxField(.init("Physical Disks", physicalDisks.isEmpty ? "—" : physicalDisks.joined(separator: " · ")),
                       wrapsValue: true)
        }
    }

    private var linuxNetworkCard: some View {
        let latest = recent.last?.linux
        let names = latest?.interfaces.keys.sorted() ?? []
        let name = [selectedInterfaceID, latest?.defaultInterface].compactMap { $0 }.first(where: names.contains) ?? names.first
        let interface = name.flatMap { linux?.interfaces[$0] }
        let series = recent.map { sample in name.flatMap { sample.linux?.interfaces[$0] } }

        return linuxPanel("Network", icon: "network", tint: .cyan) {
            linuxReading(MetricDisplay.rate(interface?.download), caption: String(localized: "Download"))
            linuxTrendKey("Download", "Upload", tint: .cyan)
            linuxTrend("network", tint: .cyan, series: [series.map { $0?.download }, series.map { $0?.upload }])
            linuxFields([
                .init("Upload", MetricDisplay.rate(interface?.upload)),
                .init("RX Bytes", bytes(interface?.counters.input)),
                .init("TX Bytes", bytes(interface?.counters.output))
            ])
        } accessory: {
            if let name {
                Picker("Network Interface", selection: Binding(get: { name }, set: { selectedInterfaceID = $0 })) {
                    ForEach(names, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 170, alignment: .trailing)
            }
        }
        .help("Rates and byte counters are for the selected Linux network interface.")
    }

    private func linuxUptimeCard(wide: Bool) -> some View {
        let loads = linux?.loads
        let layout = wide
            ? AnyLayout(HStackLayout(alignment: .center, spacing: 22))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))

        return linuxPanel("Uptime", icon: "clock.arrow.circlepath", tint: .indigo) {
            layout {
                VStack(alignment: .leading, spacing: 10) {
                    linuxReading(MetricDisplay.uptime(displayed?.uptime), caption: String(localized: "Since boot"))
                    linuxFields([
                        .init("Load (1 min)", loads.map { formatLoad($0.one) } ?? "—"),
                        .init("Load (5 min)", loads.map { formatLoad($0.five) } ?? "—"),
                        .init("Load (15 min)", loads.map { formatLoad($0.fifteen) } ?? "—")
                    ])
                }
                .frame(width: wide ? 266 : nil, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Load (1 min)").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    linuxTrend("uptime", tint: .indigo, series: [recent.map { $0.linux?.loads?.one }])
                }
            }
        }
    }

    private func linuxReading(_ value: String, caption: String?, label: LocalizedStringKey? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(value).font(.title.weight(.semibold).monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.75)
                if let label {
                    Text(label).font(.callout).foregroundStyle(.secondary)
                }
            }
            Text(caption ?? " ").font(.callout).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
        }
        .accessibilityElement(children: .combine)
    }

    private func linuxFields(_ fields: [DashboardField]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                linuxField(field)
            }
        }
    }

    private func linuxField(_ field: DashboardField, wrapsValue: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(field.label).font(.caption).foregroundStyle(.secondary)
            Text(field.value).font(.callout.weight(.medium).monospacedDigit())
                .lineLimit(wrapsValue ? nil : 1)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: wrapsValue)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func linuxTrend(_ id: String, tint: Color, series: [[Double?]],
                            axisLabels: MonitorTrend.AxisLabels = .hidden) -> some View {
        MonitorTrend(series: series, dates: recent.map(\.date), tint: tint, ceiling: axisLabels == .percent ? 100 : nil,
                     selectedDate: hoveredSample?.date, axisLabels: axisLabels) { date in
            updateHover(date: date, from: id)
        }
        .frame(height: 72)
        .accessibilityHidden(true)
    }

    private func linuxCapacityBar(_ label: LocalizedStringKey, percentage: Double?, tint: Color) -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            LinuxUsageBar(percentage: percentage, tint: tint).frame(height: 7)
                .accessibilityHidden(true)
            Text(percent(percentage)).monospacedDigit().fontWeight(.medium)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    private func linuxTrendKey(_ solid: LocalizedStringKey, _ dashed: LocalizedStringKey, tint: Color) -> some View {
        HStack(spacing: 14) {
            linuxLineLabel(solid, tint: tint, dash: [])
            linuxLineLabel(dashed, tint: tint.opacity(0.65), dash: [3, 2])
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func linuxLineLabel(_ title: LocalizedStringKey, tint: Color, dash: [CGFloat]) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 1, y: 2))
                path.addLine(to: CGPoint(x: 15, y: 2))
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: dash))
            .frame(width: 16, height: 4)
            .accessibilityHidden(true)
            Text(title)
        }
    }
}

@MainActor func linuxPanel<Content: View, Accessory: View>(
    _ title: LocalizedStringKey, icon: String, tint: Color,
    @ViewBuilder content: () -> Content, @ViewBuilder accessory: () -> Accessory = { EmptyView() }
) -> some View {
    VStack(alignment: .leading, spacing: 10) {
        HStack {
            Label {
                Text(title).font(.headline)
            } icon: {
                Image(systemName: icon).foregroundStyle(tint)
            }
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            accessory()
        }
        .frame(minHeight: 22)
        content()
    }
    .workspaceCard()
    .accessibilityElement(children: .contain)
}

private struct LinuxCoreTile: View {
    let core: CPUCoreSample
    let highlighted: Bool

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 2) {
                Text(verbatim: "#\(core.indexInTier)").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(MetricDisplay.percentage(core.usage)).fontWeight(.medium)
            }
            .font(.caption2.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            LinuxUsageBar(percentage: core.usage, tint: .blue).frame(height: 4)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: 5).fill(highlighted ? Color.blue.opacity(0.17) : Color.primary.opacity(0.045))
        }
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: 5).strokeBorder(.blue.opacity(0.65))
            }
        }
        .accessibilityElement(children: .ignore)
    }
}

private struct LinuxUsageBar: View {
    let percentage: Double?
    let tint: Color

    var body: some View {
        GeometryReader { geometry in
            let fraction = min(1, max(0, (percentage ?? 0) / 100))
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.12))
                if fraction > 0 {
                    Capsule().fill(tint)
                        .frame(width: min(geometry.size.width, max(2, geometry.size.width * fraction)))
                }
            }
        }
    }
}
