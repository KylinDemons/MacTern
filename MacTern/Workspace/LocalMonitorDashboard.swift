import Charts
import SwiftUI

struct MonitorDashboard: View {
    enum Source {
        case mac(MacTrafficHistory)
        case linux(coreSamplingID: Binding<UUID?>, showGPUDetails: () -> Void, sensors: LinuxSensorPanels)
        case ssh
    }

    private enum CPUChart {
        case trend, cores
    }

    private enum MemoryChart {
        case trend, composition
    }

    private struct HoverSelection: Equatable {
        let source: String
        let date: Date
    }

    let history: MonitorHistory
    let source: Source
    @Binding var refreshInterval: MonitorRefreshInterval
    @Environment(\.colorScheme) private var colorScheme
    @State private var cpuChart: CPUChart = .trend
    @State private var memoryChart: MemoryChart = .trend
    @State private var hoverSelection: HoverSelection?
    @State private var hoveredCoreIndex: Int?
    @State private var isHoveringLoad = false
    @State private var smartDrives: [LocalDiskSMART]?
    @State private var selectedDiskID: UInt64?
    @State private var diskReading: (id: UInt64, health: LocalDiskSMART.Health?)?
    @State private var networkInterfaces: [LocalNetworkDetails]?
    @State var selectedInterfaceID: String?
    @State var selectedLinuxDiskID: LinuxDiskID?

    private static let trendChartHeight: CGFloat = 30

    private var latest: MetricSample? { history.samples.last }
    var hoveredSample: MetricSample? {
        guard let date = hoverSelection?.date else { return nil }
        return recent.first { $0.date == date }
    }
    var displayed: MetricSample? { hoveredSample ?? latest }
    var linux: LinuxMetricsSample? { displayed?.linux }
    private var mac: MacMetricsSample? { displayed?.mac }
    private var readings: MacMetricsReading? { mac?.reading }
    var recent: [MetricSample] { history.samples }
    private var selectedDisk: LocalDiskSMART? {
        smartDrives?.first { $0.id == selectedDiskID } ?? smartDrives?.first
    }
    private var selectedInterface: LocalNetworkDetails? {
        networkInterfaces?.first { $0.id == selectedInterfaceID } ?? networkInterfaces?.first
    }

    var body: some View {
        switch source {
        case .mac(let traffic):
            dashboard(maxWidth: 950) {
                macDashboard(traffic)
            }
        case .linux(let coreSamplingID, let showGPUDetails, let sensors):
            GeometryReader { geometry in
                dashboard(maxWidth: 1180) {
                    linuxDashboard(wide: geometry.size.width >= 740, coreSamplingID: coreSamplingID,
                                   showGPUDetails: showGPUDetails, sensors: sensors)
                }
            }
        case .ssh:
            dashboard(maxWidth: 950) {
                sshDashboard
            }
        }
    }

    private func dashboard<Content: View>(maxWidth: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                header
                if let issue = history.issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .font(.callout)
                        .textSelection(.enabled)
                }
                content()
            }
            .frame(maxWidth: maxWidth)
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity)
        }
    }

    private func macDashboard(_ traffic: MacTrafficHistory) -> some View {
        let columns = [GridItem(.adaptive(minimum: 192, maximum: 340), spacing: 12, alignment: .top)]
        return Group {
            LazyVGrid(columns: columns, spacing: 12) {
                cpuCard
                memoryCard
                gpuCard
                neuralCard
                diskCard
                networkCard(traffic)
                batteryCard
                fanCard
            }
            detailCards
                .task { await pollDiskInventory() }
                .task(id: selectedDisk?.id) {
                    if let drive = selectedDisk { await pollDiskSMART(drive) }
                }
                .task(id: refreshInterval) { await pollNetworkDetails() }
        }
    }

    private var detailCards: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                diskSMARTCard.frame(minWidth: 240)
                networkDetailsCard.frame(minWidth: 240)
            }
            VStack(alignment: .leading, spacing: 12) {
                diskSMARTCard
                networkDetailsCard
            }
        }
    }

    private var diskSMARTCard: some View {
        detailCard("Disk SMART", icon: "internaldrive") {
            if let drive = selectedDisk {
                diskSMARTDetails(drive)
            } else if smartDrives != nil {
                Text("No physical disks detected").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Reading SMART data…")
            }
        } accessory: {
            if let drives = smartDrives, let selected = selectedDisk {
                Picker("Physical Disk", selection: Binding(
                    get: { selectedDisk?.id ?? selected.id },
                    set: { selectedDiskID = $0 }
                )) {
                    ForEach(drives) { drive in
                        Text(drive.model == drive.bsdName ? drive.bsdName : "\(drive.bsdName) · \(drive.model)")
                            .tag(drive.id)
                    }
                }
            }
        }
    }

    private func diskSMARTDetails(_ drive: LocalDiskSMART) -> some View {
        let snapshot = diskReading.flatMap { $0.id == drive.id ? $0 : nil }
        let health = snapshot?.health
        let description = [diskKind(drive.kind), drive.bus, drive.capacity.map(MetricDisplay.bytes)]
            .compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(drive.model).font(.subheadline.weight(.semibold))
                Spacer(minLength: 6)
                switch health {
                case .nvme(let nvme):
                    diskSMARTStatus(nvme.status, flags: nvme.criticalWarning)
                case .ata(let ata):
                    if let status = ata.status(for: drive.kind) { diskSMARTStatus(status) }
                case nil:
                    EmptyView()
                }
            }
            Text(description).font(.caption2).foregroundStyle(.secondary)
            switch health {
            case .nvme(let nvme):
                nvmeSMARTDetails(nvme)
            case .ata(let ata):
                ataSMARTDetails(ata, drive: drive)
            case nil:
                if snapshot == nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Reading SMART data…")
                } else {
                    Text("SMART data unavailable").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func diskKind(_ kind: LocalDiskSMART.Kind) -> String {
        switch kind {
        case .ssd: "SSD"
        case .hdd: String(localized: "HDD")
        case .unknown: String(localized: "Unknown Disk Type")
        }
    }

    private func nvmeSMARTDetails(_ health: LocalDiskSMART.NVMeHealth) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let remaining = Double(max(0, 100 - health.lifeUsed))
            HStack(alignment: .top, spacing: 8) {
                field(.init("Estimated Life Remaining", percent(remaining)))
                    .help("Based on the SSD’s reported NVMe endurance usage.")
                field(.init("SSD Temperature", temperature(health.temperatureCelsius)))
                field(.init("Media Errors (0E)", health.mediaErrors?.formatted() ?? "—"))
                    .help("Unrecovered media and data integrity errors reported by the NVMe drive.")
            }
            HStack(alignment: .top, spacing: 8) {
                field(.init("Available Spare", percent(health.availableSpare.map(Double.init))))
                field(.init("Lifetime Host Writes", bytes(health.bytesWritten)))
                field(.init("Power-On Hours", powerOnHours(health.powerOnHours)))
            }
        }
    }

    private func ataSMARTDetails(_ health: LocalDiskSMART.ATAHealth, drive: LocalDiskSMART) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                field(.init(drive.kind == .ssd ? "SSD Temperature" : "Disk Temperature",
                            temperature(health.temperatureCelsius)))
                field(.init("Power-On Hours", powerOnHours(health.powerOnHours)))
                if drive.kind == .hdd, let rotation = drive.rotationRate {
                    field(.init("Rotation Rate", String(localized: "\(rotation.formatted()) RPM")))
                } else {
                    field(.init("Power Cycles", health.powerCycles?.formatted() ?? "—"))
                }
            }
            if drive.kind == .hdd {
                HStack(alignment: .top, spacing: 8) {
                    field(.init("Reallocated Sectors (05)", health.reallocatedSectors?.formatted() ?? "—"))
                    field(.init("Pending Sectors (C5)", health.pendingSectors?.formatted() ?? "—"))
                    field(.init("Uncorrectable Sectors (C6)", health.uncorrectableSectors?.formatted() ?? "—"))
                }
            } else if let errors = health.interfaceCRCErrors {
                HStack {
                    field(.init("Interface CRC Errors (C7)", errors.formatted()))
                }
            }
        }
    }

    private func temperature(_ celsius: Int?) -> String {
        celsius.map { "\($0.formatted()) °C" } ?? "—"
    }

    private func powerOnHours(_ hours: UInt64?) -> String {
        hours.map { String(localized: "\($0.formatted()) h") } ?? "—"
    }

    private func diskSMARTStatus(_ status: LocalDiskSMART.Status, flags: UInt8? = nil) -> some View {
        let title: Text
        let tint: Color
        switch status {
        case .normal:
            title = Text("No Critical Warnings")
            tint = .green
        case .advisory:
            title = Text("SMART Advisory")
            tint = colorScheme == .dark ? .yellow : Color(red: 0.50, green: 0.36, blue: 0)
        case .critical:
            if let flags {
                let code = String(format: "0x%02X", flags)
                title = Text("Critical Warning (\(code))")
            } else {
                title = Text("Critical Warning")
            }
            tint = colorScheme == .dark ? .red : Color(red: 0.72, green: 0.14, blue: 0.15)
        }
        return title.font(.caption.weight(.medium)).foregroundStyle(tint)
    }

    private var networkDetailsCard: some View {
        detailCard("Network Details", icon: "network") {
            if let details = selectedInterface {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        networkStatus(details.link).font(.subheadline.weight(.semibold))
                        Spacer(minLength: 6)
                        Text(details.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Interface \(details.id)"))
                    }
                    networkLinkDetails(details.link)
                    Divider()
                    ipAddresses("IPv4", values: details.ipv4)
                    ipAddresses("IPv6", values: details.ipv6)
                }
            } else if networkInterfaces != nil {
                Text("No physical network interfaces detected").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Reading network details…")
            }
        } accessory: {
            if let interfaces = networkInterfaces, let selected = selectedInterface {
                Picker("Physical Network Interface", selection: Binding(
                    get: { selectedInterface?.id ?? selected.id },
                    set: { selectedInterfaceID = $0 }
                )) {
                    ForEach(interfaces) { details in
                        Text(details.name.contains(details.id) ? details.name : "\(details.name) (\(details.id))")
                            .tag(details.id)
                    }
                }
            }
        }
    }

    private func networkStatus(_ link: LocalNetworkDetails.Link) -> Text {
        switch link {
        case .wiFi(let wifi):
            guard let wifi else { return Text("Wi-Fi Status Unavailable") }
            guard wifi.poweredOn else { return Text("Wi-Fi Off") }
            return wifi.isConnected ? Text("Wi-Fi Connected") : Text("Wi-Fi Not Connected")
        case .ethernet(let ethernet):
            guard let connected = ethernet.isConnected else { return Text("Ethernet Status Unavailable") }
            return connected ? Text("Ethernet Connected") : Text("Ethernet Not Connected")
        }
    }

    private func networkLinkDetails(_ link: LocalNetworkDetails.Link) -> some View {
        HStack(alignment: .top, spacing: 8) {
            switch link {
            case .wiFi(let wifi):
                let signal = wifi?.signal.map { "\($0.formatted()) dBm" } ?? "—"
                field(.init("Wi-Fi Link Rate", linkRate(wifi?.transmitRate)))
                    .help("Current Wi-Fi transmit link rate reported by macOS.")
                field(.init("Wi-Fi Protocol", wifi?.protocolName ?? "—"))
                field(.init("Wi-Fi Signal", signal))
            case .ethernet(let ethernet):
                let duplex = ethernet.fullDuplex.map {
                    $0 ? String(localized: "Full Duplex") : String(localized: "Half Duplex")
                }
                field(.init("Ethernet Link Rate", linkRate(ethernet.linkRate)))
                field(.init("Ethernet Media", ethernet.media ?? "—"))
                field(.init("Duplex", duplex ?? "—"))
            }
        }
    }

    private func linkRate(_ rate: Double?) -> String {
        guard let rate else { return "—" }
        return String(localized: "\(rate.formatted(.number.precision(.fractionLength(0...1)))) Mbps")
    }

    private func ipAddresses(_ label: LocalizedStringKey, values: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .fixedSize()
            VStack(alignment: .trailing, spacing: 2) {
                ForEach(values.isEmpty ? ["—"] : values, id: \.self) { value in
                    Text(value)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    private func pollDiskInventory() async {
        while !Task.isCancelled {
            let snapshot = await Task.detached(priority: .utility) { LocalDiskSMART.list() }.value
            guard !Task.isCancelled else { return }
            smartDrives = snapshot
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    private func pollDiskSMART(_ drive: LocalDiskSMART) async {
        while !Task.isCancelled {
            let health = await Task.detached(priority: .utility) { drive.readHealth() }.value
            guard !Task.isCancelled else { return }
            diskReading = (drive.id, health)
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func pollNetworkDetails() async {
        let interval = refreshInterval.duration
        while !Task.isCancelled {
            let snapshot = await Task.detached(priority: .utility) { LocalNetworkDetails.read() }.value
            guard !Task.isCancelled else { return }
            networkInterfaces = snapshot
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Live Monitor")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let hovered = hoveredSample {
                hoverBadge(for: hovered)
            }
            Spacer()
            if latest == nil && history.issue == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Collecting the first sample…")
            }
            Picker("Refresh Frequency", selection: $refreshInterval) {
                ForEach(MonitorRefreshInterval.allCases, id: \.self) { interval in
                    Text(interval.duration, format: .units(allowed: [.seconds], width: .wide))
                        .tag(interval)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .help("How often the host metrics are sampled.")
            if case .linux = source {
                LinuxMonitorHelpButton()
            }
        }
    }

    private func hoverBadge(for sample: MetricSample) -> some View {
        let time = sample.date.formatted(date: .omitted, time: .standard)
        let text: String
        if let latest {
            let age = max(0, Int(latest.date.timeIntervalSince(sample.date).rounded()))
            if age == 0 {
                text = String(localized: "\(time) · Latest")
            } else {
                let elapsed = Duration.seconds(age).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
                text = String(localized: "\(time) · \(elapsed) ago")
            }
        } else {
            text = time
        }
        return Label(text, systemImage: "clock")
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary, in: Capsule())
            .lineLimit(1)
            .accessibilityLabel(String(localized: "Inspecting sample from \(time)"))
    }

    private var hoveredCore: CPUCoreSample? {
        guard let index = hoveredCoreIndex, let cores = displayedCores, cores.indices.contains(index) else { return nil }
        return cores[index]
    }

    private var displayedCores: [CPUCoreSample]? { mac?.cpuCores }

    private var expectedCoreTiers: [CPUCoreTier] {
        let raw = MacMetricsCollector.cpuCoreTiers(count: readings?.cores ?? 0)
        var ordered: [CPUCoreTier] = []
        ordered.reserveCapacity(raw.count)
        for tier in CPUCoreTier.allCases {
            ordered.append(contentsOf: raw.filter { $0 == tier })
        }
        return ordered
    }

    private var cpuCard: some View {
        let cores = displayedCores ?? []
        let clusters = mac?.cpuClusters ?? []
        let expectedTiers = expectedCoreTiers
        let loads = readings?.loadAverages
        let hasThreeTiers = (clusters.isEmpty ? Set(expectedTiers).count : clusters.count) >= 3
        let caption: String?
        if cpuChart == .cores, let hoveredCore {
            caption = coreCaption(hoveredCore)
        } else {
            caption = (readings?.cores).map { String(localized: "\($0) logical cores") }
        }
        return monitorGroup("CPU", icon: "cpu") {
            VStack(alignment: .leading, spacing: 8) {
                resourceSummary(value: percent(displayed?.cpuUsage), caption: caption, status: nil)
                switch cpuChart {
                case .trend:
                    ZStack(alignment: .bottomTrailing) {
                        MonitorTrend(series: [recent.map(\.cpuUsage)], dates: recent.map(\.date),
                                     tint: .blue, ceiling: 100, selectedDate: hoveredSample?.date) { date in
                            updateHover(date: date, from: "cpu")
                        }
                        .frame(height: Self.trendChartHeight)
                        .accessibilityHidden(true)
                        if isHoveringLoad, let loads {
                            loadAverageBadge(loads)
                        }
                    }
                    HStack(alignment: .top, spacing: 6) {
                        field(.init("User CPU", percent(mac?.cpuUser)))
                        field(.init("System CPU", percent(mac?.cpuSystem)))
                        loadAverageField(loads)
                    }
                case .cores:
                    ZStack(alignment: .bottomTrailing) {
                        CPUCoresChart(cores: cores, expectedTiers: expectedTiers, hoveredIndex: $hoveredCoreIndex,
                                      tint: { coreTierTint($0, hasThreeTiers: hasThreeTiers) },
                                      accessibilityLabel: coreCaption)
                            .frame(height: Self.trendChartHeight)
                        if isHoveringLoad, let loads {
                            loadAverageBadge(loads)
                        }
                    }
                    cpuCoreFields(clusters: clusters, expectedTiers: expectedTiers, loads: loads)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Picker("CPU Chart", selection: $cpuChart) {
                Text("Trend").tag(CPUChart.trend)
                Text("Cores").tag(CPUChart.cores)
            }
            .pickerStyle(.segmented)
            .appAccentTint()
            .controlSize(.mini)
            .labelsHidden()
            .fixedSize()
            .padding(.trailing, 10)
        }
    }

    private func cpuCoreFields(clusters: [MacCPUClusterSample],
                               expectedTiers: [CPUCoreTier], loads: LoadAverages?) -> some View {
        let tierOrder = clusters.isEmpty
            ? CPUCoreTier.allCases.filter { expectedTiers.contains($0) }
            : clusters.map(\.tier)
        let usageByTier = Dictionary(uniqueKeysWithValues: clusters.map { ($0.tier, $0.usage) })
        let hasThreeTiers = tierOrder.count >= 3
        return HStack(alignment: .top, spacing: 6) {
            if tierOrder.count >= 2 {
                ForEach(tierOrder.prefix(3), id: \.self) { tier in
                    field(.init(coreTierTitle(tier), percent(usageByTier[tier]),
                                tint: coreTierTint(tier, hasThreeTiers: hasThreeTiers)))
                }
            } else {
                field(.init("Avg.", percent(clusters.first?.usage ?? displayed?.cpuUsage)))
                loadAverageField(loads)
            }
        }
    }

    private func loadAverageField(_ loads: LoadAverages?) -> some View {
        let one = loads.map { formatLoad($0.one) } ?? "—"
        return VStack(alignment: .leading, spacing: 2) {
            Text("Load (1 min)")
                .font(.caption2)
                .foregroundStyle(isHoveringLoad && loads != nil ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
            Text(one)
                .font(.caption.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.68)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { isHoveringLoad = $0 }
        .onDisappear { isHoveringLoad = false }
        .accessibilityElement(children: .combine)
        .accessibilityValue(loads.map(loadAverageAccessibility) ?? one)
    }

    private func loadAverageBadge(_ loads: LoadAverages) -> some View {
        Text(loadAverageSummary(loads))
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.78)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 4, y: 1)
            .allowsHitTesting(false)
    }

    func formatLoad(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }

    private func loadAverageSummary(_ loads: LoadAverages) -> String {
        String(localized: "1m \(formatLoad(loads.one)) · 5m \(formatLoad(loads.five)) · 15m \(formatLoad(loads.fifteen))")
    }

    private func loadAverageAccessibility(_ loads: LoadAverages) -> String {
        String(localized: "Load averages: 1 min \(formatLoad(loads.one)), 5 min \(formatLoad(loads.five)), 15 min \(formatLoad(loads.fifteen))")
    }

    private func coreTierTitle(_ tier: CPUCoreTier) -> LocalizedStringKey {
        switch tier {
        case .superCore: "Super"
        case .performance: "Performance"
        case .efficiency: "Efficiency"
        case .general: "Cores"
        }
    }

    private func coreTierTint(_ tier: CPUCoreTier, hasThreeTiers: Bool) -> Color {
        switch tier {
        case .superCore: hasThreeTiers ? .indigo : .blue
        case .performance: .blue
        case .efficiency: .cyan
        case .general: .blue
        }
    }

    func coreCaption(_ core: CPUCoreSample) -> String {
        let usage = percent(core.usage)
        switch core.tier {
        case .superCore: return String(localized: "Super \(core.indexInTier) · \(usage)")
        case .performance: return String(localized: "Performance \(core.indexInTier) · \(usage)")
        case .efficiency: return String(localized: "Efficiency \(core.indexInTier) · \(usage)")
        case .general: return String(localized: "Core \(core.indexInTier) · \(usage)")
        }
    }

    private var memoryFields: [DashboardField] {
        let memory = readings?.memory
        return [.init("App", bytes(memory?.apps)), .init("Wired", bytes(memory?.wired)),
                .init("Compressed", bytes(memory?.compressed))]
    }

    private var memoryCard: some View {
        let memory = readings?.memory
        return monitorGroup("Memory", icon: "memorychip") {
            VStack(alignment: .leading, spacing: 8) {
                resourceSummary(value: bytes(displayed?.memoryUsed),
                                caption: displayed?.memoryTotal.map { String(localized: "\(bytes($0)) total") },
                                status: memoryPressure(memory?.pressure))
                switch memoryChart {
                case .trend:
                    resourceTrend(id: "memory", tint: .teal, fields: memoryFields, series: [recent.map(\.memoryUsage)], ceiling: 100)
                case .composition:
                    ZStack(alignment: .leading) {
                        trendHeightReference
                        memoryComposition
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Picker("Memory Chart", selection: $memoryChart) {
                Text("Trend").tag(MemoryChart.trend)
                Text("Composition").tag(MemoryChart.composition)
            }
            .pickerStyle(.segmented)
            .appAccentTint()
            .controlSize(.mini)
            .labelsHidden()
            .fixedSize()
            .padding(.trailing, 10)
        }
    }

    private var gpuCard: some View {
        let gpu = readings?.gpu
        let values = recent.map { $0.mac?.reading.gpu?.active }
        return resource("GPU", id: "gpu", icon: "square.3.layers.3d", tint: .purple, value: percent(gpu?.active),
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
        func activityText(_ value: Double?, estimated: Bool) -> String {
            guard let value else { return "—" }
            let formatted = percent(value)
            return estimated ? "≈ \(formatted)" : formatted
        }
        return resource("Neural Engine", id: "neural", icon: "brain", tint: .indigo,
                        value: activityText(neural?.activity?.percentage,
                                            estimated: neural?.activity?.source.isEstimate == true),
                        caption: cores,
                        fields: [
                            .init(neural?.estimatedBandwidth == true ? "Est. Traffic" : "Memory Traffic",
                                  neural?.estimatedBandwidth == true ? "≈ \(bandwidth)" : bandwidth),
                            .init("Avg.", activityText(mean(values), estimated: source?.isEstimate == true)),
                            .init("Peak", activityText(values.compactMap { $0 }.max(), estimated: source?.isEstimate == true))
                        ], series: [values], ceiling: 100)
            .help("Activity and memory traffic depend on the chip. When interconnect data is used, activity is estimated from the share of time the Neural Engine interconnect requests a voltage above its minimum. Average and peak use recent samples from the same source.")
    }

    private var diskCard: some View {
        let free = displayed.flatMap { sample in sample.diskTotal.flatMap { total in sample.diskUsed.map { total - $0 } } }
        return resource("Disk", id: "disk", icon: "internaldrive", tint: .orange, value: bytes(free),
                        caption: displayed?.diskTotal.map { String(localized: "Free of \(bytes($0))") }, fields: [
                            .init("Read", MetricDisplay.rate(mac?.diskRead)), .init("Write", MetricDisplay.rate(mac?.diskWrite))
                        ], series: [recent.map { $0.mac?.diskRead }, recent.map { $0.mac?.diskWrite }])
            .help("The solid line shows reads and the dashed line shows writes.")
    }

    private func networkCard(_ traffic: MacTrafficHistory) -> some View {
        let totals = traffic.totals(at: .now)
        return resource("Network", id: "network", icon: "network", tint: .cyan, value: MetricDisplay.rate(mac?.download),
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
        return resource("Battery", id: "battery", icon: "battery.75percent", tint: .green, value: level,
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
        return resource("Fans", id: "fans", icon: "fan", tint: .mint, value: value,
                        caption: fans.map { String(localized: "\($0.count) detected") },
                        fields: [
                            .init("Avg.", rpm([mean(fastestSpeeds)])),
                            .init("Peak", rpm([fastestSpeeds.compactMap { $0 }.max()]))
                        ], series: isFanless ? [] : [fastestSpeeds])
            .help("The trend, average and peak use the fastest fan in each sample.")
    }

    private var memoryRows: [DistributionRow] {
        if let memory = readings?.memory {
            return [.init("App", memory.apps, tint: .teal), .init("Wired", memory.wired, tint: .blue),
                    .init("Compressed", memory.compressed, tint: .indigo), .init("Cached", memory.cached, tint: .gray),
                    .init("Free", memory.free, tint: .gray.opacity(0.35))]
        }
        return []
    }

    @ViewBuilder private var memoryComposition: some View {
        let rows = memoryRows
        if !rows.isEmpty {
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
                VStack(spacing: 0) {
                    Text(percent(displayed?.memoryUsage))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text("In Use")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 9)
                .accessibilityElement(children: .combine)
            }
            .frame(width: 54, height: 54)

            HStack(alignment: .center, spacing: 8) {
                ring
                memoryLegend(rows)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Waiting for memory data").font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var trendHeightReference: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.frame(height: Self.trendChartHeight)
            field(.init(" ", " "))
        }
        .hidden()
        .accessibilityHidden(true)
    }

    private func resource(_ title: LocalizedStringKey, id: String, icon: String, tint: Color, value: String,
                          caption: String?, status: (String, Color)? = nil, fields: [DashboardField],
                          series: [[Double?]], ceiling: Double? = nil) -> some View {
        monitorGroup(title, icon: icon) {
            VStack(alignment: .leading, spacing: 8) {
                resourceSummary(value: value, caption: caption, status: status)
                resourceTrend(id: id, tint: tint, fields: fields, series: series, ceiling: ceiling)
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

    @ViewBuilder private func resourceTrend(id: String, tint: Color, fields: [DashboardField], series: [[Double?]],
                                            ceiling: Double?) -> some View {
        Group {
            if series.isEmpty {
                Color.clear
            } else {
                MonitorTrend(series: series, dates: recent.map(\.date), tint: tint, ceiling: ceiling,
                             selectedDate: hoveredSample?.date) { date in
                    updateHover(date: date, from: id)
                }
            }
        }
        .frame(height: Self.trendChartHeight)
        .accessibilityHidden(true)
        HStack(alignment: .top, spacing: 6) {
            ForEach(Array(fields.enumerated()), id: \.offset) { _, item in field(item) }
        }
    }

    func updateHover(date: Date?, from source: String) {
        let next = date.flatMap(nearestSample(to:)).map { HoverSelection(source: source, date: $0.date) }
        if let next {
            if hoverSelection != next { hoverSelection = next }
        } else if hoverSelection?.source == source {
            hoverSelection = nil
        }
    }

    private func nearestSample(to target: Date) -> MetricSample? {
        guard !recent.isEmpty else { return nil }
        if let index = recent.firstIndex(where: { $0.date >= target }), index > 0 {
            let previous = recent[index - 1]
            let next = recent[index]
            if next.date.timeIntervalSince(previous.date) <= MonitorHistory.maximumSampleGap {
                return target.timeIntervalSince(previous.date) <= next.date.timeIntervalSince(target)
                    ? previous : next
            }
        }
        guard let best = recent.min(by: {
            abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target))
        }) else { return nil }
        let edgeTolerance = max(TimeInterval(refreshInterval.rawValue) * 0.75, 4)
        return abs(best.date.timeIntervalSince(target)) <= edgeTolerance ? best : nil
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

    private func detailCard<Content: View, Accessory: View>(_ title: LocalizedStringKey, icon: String,
                                                           @ViewBuilder content: () -> Content,
                                                           @ViewBuilder accessory: () -> Accessory) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Label(title, systemImage: icon)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                accessory()
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 148, alignment: .trailing)
            }
            .font(.callout)
            .padding(.horizontal, 11)
            GroupBox {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            }
        }
    }

    private func field(_ item: DashboardField) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if let tint = item.tint {
                    Circle().fill(tint).frame(width: 5, height: 5).accessibilityHidden(true)
                }
                Text(item.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.78)
            }
            Text(item.value).font(.caption.weight(.medium).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.68)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func memoryLegend(_ rows: [DistributionRow]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 4) {
                    Circle().fill(row.tint).frame(width: 5, height: 5).accessibilityHidden(true)
                    Text(row.label).lineLimit(1).minimumScaleFactor(0.78)
                    Spacer(minLength: 4)
                    Text(bytes(row.value))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .layoutPriority(1)
                }
                .font(.system(size: 9.5))
                .accessibilityElement(children: .combine)
            }
        }
    }

    func percent(_ value: Double?) -> String { MetricDisplay.percentage(value) }
    func bytes(_ value: UInt64?) -> String { value.map(MetricDisplay.bytes) ?? "—" }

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

struct DashboardField {
    let label: LocalizedStringKey
    let value: String
    let tint: Color?
    init(_ label: LocalizedStringKey, _ value: String, tint: Color? = nil) {
        self.label = label
        self.value = value
        self.tint = tint
    }
}

private struct CPUCoresChart: View {
    let cores: [CPUCoreSample]
    let expectedTiers: [CPUCoreTier]
    @Binding var hoveredIndex: Int?
    let tint: (CPUCoreTier) -> Color
    let accessibilityLabel: (CPUCoreSample) -> String

    var body: some View {
        let count = cores.isEmpty ? expectedTiers.count : cores.count
        let barSpacing: CGFloat = count > 16 ? 1.5 : 3
        let cornerRadius: CGFloat = count > 16 ? 1 : 2
        let separatorWidth: CGFloat = count > 16 ? 3 : 5

        Group {
            if count == 0 {
                Color.clear
            } else {
                let bars = HStack(alignment: .bottom, spacing: barSpacing) {
                    ForEach(0..<count, id: \.self) { index in
                        let tier = cores.isEmpty ? expectedTiers[index] : cores[index].tier
                        let previousTier = index > 0
                            ? (cores.isEmpty ? expectedTiers[index - 1] : cores[index - 1].tier)
                            : nil
                        if let previousTier, previousTier != tier {
                            Rectangle()
                                .fill(.secondary.opacity(0.25))
                                .frame(width: 1)
                                .padding(.vertical, 3)
                                .frame(width: separatorWidth)
                                .accessibilityHidden(true)
                        }
                        let core = cores.indices.contains(index) ? cores[index] : nil
                        coreBar(index: index, core: core, color: tint(tier), cornerRadius: cornerRadius)
                    }
                }
                if count > 32 {
                    ScrollView(.horizontal) { bars.frame(width: CGFloat(count) * 7) }
                        .scrollIndicators(.hidden)
                } else {
                    bars
                }
            }
        }
        .onDisappear { hoveredIndex = nil }
    }

    private func coreBar(index: Int, core: CPUCoreSample?, color: Color, cornerRadius: CGFloat) -> some View {
        let isHovered = hoveredIndex == index
        let isDimmed = hoveredIndex != nil && !isHovered
        return GeometryReader { geometry in
            let clamped = min(max(core?.usage ?? 0, 0), 100)
            let fillHeight = clamped > 0 ? max(2, geometry.size.height * clamped / 100) : 0
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.primary.opacity(isHovered ? 0.15 : 0.07))
                if fillHeight > 0 {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(color.opacity(isDimmed ? 0.45 : 1))
                        .frame(height: fillHeight)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                if core != nil { hoveredIndex = index }
            } else if hoveredIndex == index {
                hoveredIndex = nil
            }
        }
        .accessibilityLabel(core.map(accessibilityLabel) ?? "")
        .accessibilityHidden(core == nil)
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

struct MonitorTrend: View {
    enum AxisLabels {
        case hidden, percent, temperature

        func label(for value: Double) -> String? {
            switch self {
            case .hidden: nil
            case .percent: MetricDisplay.percentage(value)
            case .temperature: LinuxSensorChannel.Kind.temperature.formatted(value)
            }
        }
    }

    let series: [[Double?]]
    let dates: [Date]
    let tint: Color
    let ceiling: Double?
    let selectedDate: Date?
    var axisLabels: AxisLabels = .hidden
    var seriesColors: [Color] = []
    let onHover: (Date?) -> Void

    private struct Sample: Identifiable {
        let date: Date
        let value: Double
        let segment: Int

        var id: Date { date }
    }

    var body: some View {
        let latest = dates.last ?? .distantPast
        let domain = verticalDomain
        let plotted = series.map(samples(in:))

        Chart {
            if let selectedDate {
                RuleMark(x: .value("Time", selectedDate))
                    .foregroundStyle(.secondary.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(Array(plotted.enumerated()), id: \.offset) { index, points in
                let hasColor = seriesColors.indices.contains(index)
                let color = hasColor ? seriesColors[index] : index == 0 ? tint : tint.opacity(0.65)
                ForEach(points) { point in
                    LineMark(
                        x: .value("Time", point.date),
                        y: .value("Usage", point.value),
                        series: .value("Series", "\(index)-\(point.segment)")
                    )
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: hasColor || index == 0 ? [] : [3, 2]))
                }
                if let selectedDate {
                    if let point = points.first(where: { $0.date == selectedDate }) {
                        PointMark(x: .value("Time", point.date), y: .value("Usage", point.value))
                            .foregroundStyle(color.opacity(0.28))
                            .symbolSize(56)
                        PointMark(x: .value("Time", point.date), y: .value("Usage", point.value))
                            .foregroundStyle(color)
                            .symbolSize(20)
                    }
                } else if let point = points.last, point.date == latest {
                    PointMark(x: .value("Time", point.date), y: .value("Usage", point.value))
                        .foregroundStyle(color)
                        .symbolSize(10)
                }
            }
        }
        .chartXScale(domain: latest.addingTimeInterval(-MonitorHistory.trendDuration)...latest,
                     range: .plotDimension(padding: 3))
        .chartYScale(domain: domain, range: .plotDimension(padding: 3))
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: [domain.lowerBound, (domain.lowerBound + domain.upperBound) / 2, domain.upperBound]) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                if let number = value.as(Double.self), let label = axisLabels.label(for: number) {
                    AxisValueLabel {
                        Text(label)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear
                    .contentShape(Rectangle())
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        switch phase {
                        case .active(let location):
                            guard !dates.isEmpty, let anchor = proxy.plotFrame else {
                                onHover(nil)
                                return
                            }
                            let frame = geometry[anchor]
                            guard frame.width > 0 else {
                                onHover(nil)
                                return
                            }
                            let plotX = min(max(location.x - frame.origin.x, 0), frame.width)
                            onHover(proxy.value(atX: plotX, as: Date.self))
                        case .ended:
                            onHover(nil)
                        }
                    }
            }
        }
        .onDisappear { onHover(nil) }
    }

    private var verticalDomain: ClosedRange<Double> {
        if let ceiling, axisLabels != .temperature { return 0...max(1, ceiling) }
        let values = series.flatMap { $0 }.compactMap { $0 }.filter(\.isFinite)
        let maximum = values.max() ?? 0
        guard axisLabels == .temperature else { return 0...max(1, maximum) }
        let minimum = values.min() ?? 0
        let padding = max(2, (maximum - minimum) * 0.08)
        return (floor((minimum - padding) / 5) * 5)...(ceil((maximum + padding) / 5) * 5)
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
