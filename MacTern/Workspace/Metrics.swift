import Foundation
import Observation

enum MonitorRefreshInterval: Int, CaseIterable {
    case oneSecond = 1
    case twoSeconds = 2
    case fiveSeconds = 5
    case tenSeconds = 10

    var duration: Duration { .seconds(rawValue) }
}

enum CPUCoreTier: String, Hashable, CaseIterable, Sendable {
    case superCore = "Super"
    case performance = "Performance"
    case efficiency = "Efficiency"
    case general = "General"
}

struct CPUCoreSample: Sendable {
    let tier: CPUCoreTier
    let indexInTier: Int
    let usage: Double?
}

struct LoadAverages: Sendable {
    let one: Double
    let five: Double
    let fifteen: Double
}

struct MetricSample: Identifiable {
    let date: Date
    let cpuUsage: Double?
    let memoryUsage: Double?
    let memoryUsed: UInt64?
    let memoryTotal: UInt64?
    let diskUsed: UInt64?
    let diskTotal: UInt64?
    let uptime: TimeInterval?
    let linux: LinuxMetricsSample?
    let mac: MacMetricsSample?
    let download: Double?
    let upload: Double?

    var id: Date { date }
}

struct MetricReading {
    let time = Date()
    let monotonic = ProcessInfo.processInfo.systemUptime
    var cpuTotal: UInt64?
    var cpuIdle: UInt64?
    var cpuPercent: Double?
    var memoryUsed: UInt64?
    var memoryTotal: UInt64?
    var diskUsed: UInt64?
    var diskTotal: UInt64?
    var uptime: TimeInterval?
    var linux: LinuxMetricsReading?
    var mac: MacMetricsReading?
    var networkCounters: [String: TrafficCounterPair] = [:]

    @MainActor func sample(after previous: MetricReading?) -> MetricSample {
        let total = Self.delta(cpuTotal, previous?.cpuTotal)
        let idle = Self.delta(cpuIdle, previous?.cpuIdle)
        let elapsed = previous.map { monotonic - $0.monotonic } ?? 0
        let cpu = cpuPercent ?? Self.percentage(Self.delta(total, idle), of: total)
        let network = TrafficCounterPair.difference(networkCounters, from: previous?.networkCounters ?? [:])
        let remoteElapsed: TimeInterval
        if let uptime, let oldUptime = previous?.uptime {
            remoteElapsed = uptime - oldUptime
        } else {
            remoteElapsed = elapsed
        }
        return MetricSample(date: time, cpuUsage: cpu,
                            memoryUsage: Self.percentage(memoryUsed, of: memoryTotal),
                            memoryUsed: memoryUsed, memoryTotal: memoryTotal,
                            diskUsed: diskUsed, diskTotal: diskTotal,
                            uptime: uptime,
                            linux: linux?.sample(after: previous?.linux, cpuTicks: total, elapsed: remoteElapsed),
                            mac: mac.map { macSample($0, previous: previous?.mac, cpuTicks: total, elapsed: elapsed) },
                            download: elapsed > 0 ? network.map { Double($0.input) / elapsed } : nil,
                            upload: elapsed > 0 ? network.map { Double($0.output) / elapsed } : nil)
    }

    @MainActor
    private func macSample(_ current: MacMetricsReading, previous: MacMetricsReading?,
                           cpuTicks: UInt64?, elapsed: TimeInterval) -> MacMetricsSample {
        let disk = TrafficCounterPair.difference(current.traffic.disk, from: previous?.traffic.disk ?? [:])
        let network = TrafficCounterPair.difference(current.traffic.network, from: previous?.traffic.network ?? [:])
        func rate(_ counter: UInt64?) -> Double? {
            elapsed > 0 ? counter.map { Double($0) / elapsed } : nil
        }
        let (cpuCores, cpuClusters) = Self.cpuCoreBreakdown(current: current.cpuCoreTicks, previous: previous?.cpuCoreTicks)
        var sensors = current
        sensors.cpuCoreTicks = []
        sensors.traffic = MacTrafficCounters()
        return MacMetricsSample(reading: sensors,
                                cpuUser: Self.percentage(Self.delta(current.cpuUser, previous?.cpuUser), of: cpuTicks),
                                cpuSystem: Self.percentage(Self.delta(current.cpuSystem, previous?.cpuSystem), of: cpuTicks),
                                cpuCores: cpuCores, cpuClusters: cpuClusters,
                                diskRead: rate(disk?.input), diskWrite: rate(disk?.output),
                                download: rate(network?.input), upload: rate(network?.output))
    }

    private static func cpuCoreBreakdown(
        current: [MacCPUTick],
        previous: [MacCPUTick]?
    ) -> ([CPUCoreSample], [MacCPUClusterSample]) {
        guard let previous, !current.isEmpty, current.count == previous.count else { return ([], []) }
        let tiers = MacMetricsCollector.cpuCoreTiers(count: current.count)
        guard tiers.count == current.count else { return ([], []) }

        var perTier: [CPUCoreTier: [(usage: Double, active: UInt64, total: UInt64)]] = [:]
        for index in current.indices {
            let curr = current[index]
            let prev = previous[index]
            let user = UInt64(curr.user &- prev.user)
            let system = UInt64(curr.system &- prev.system)
            let idle = UInt64(curr.idle &- prev.idle)
            let active = user + system
            let total = active + idle
            let usage = total > 0 ? min(100, Double(active) * 100 / Double(total)) : 0
            perTier[tiers[index], default: []].append((usage, active, total))
        }

        var cores: [CPUCoreSample] = []
        var clusters: [MacCPUClusterSample] = []
        cores.reserveCapacity(current.count)
        for tier in CPUCoreTier.allCases {
            guard let group = perTier[tier], !group.isEmpty else { continue }
            var clusterActive: UInt64 = 0
            var clusterTotal: UInt64 = 0
            for (offset, item) in group.enumerated() {
                cores.append(CPUCoreSample(tier: tier, indexInTier: offset + 1, usage: item.usage))
                clusterActive += item.active
                clusterTotal += item.total
            }
            let clusterUsage = clusterTotal > 0 ? min(100, Double(clusterActive) * 100 / Double(clusterTotal)) : 0
            clusters.append(MacCPUClusterSample(tier: tier, coreCount: group.count, usage: clusterUsage))
        }
        return (cores, clusters)
    }

    static func delta(_ a: UInt64?, _ b: UInt64?) -> UInt64? {
        guard let a, let b, a >= b else { return nil }
        return a - b
    }

    static func percentage(_ used: UInt64?, of total: UInt64?) -> Double? {
        guard let used, let total, total > 0 else { return nil }
        return min(100, Double(used) * 100 / Double(total))
    }
}

@MainActor @Observable
final class MonitorHistory {
    static let trendDuration: TimeInterval = 120
    static let maximumSampleGap: TimeInterval = 20
    private static let initialSampleDelay: Duration = .milliseconds(300)

    private(set) var samples: [MetricSample] = []
    private(set) var issue: String?
    private var previous: MetricReading?
    @ObservationIgnored private lazy var localCollector = MacMetricsCollector()

    func poll(_ host: HostProfile, using ssh: OpenSSH, interval: Duration,
              coreSamplingID: UUID? = nil, platform: SSHPlatform = .linux) async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let started = clock.now
            let hasBaseline = await collect(host, using: ssh, coreSamplingID: coreSamplingID, platform: platform)
            let delay: Duration
            let baseline: ContinuousClock.Instant
            if issue != nil {
                delay = .seconds(15)
                baseline = clock.now
            } else if !hasBaseline {
                // Give new aggregate or per-core counters a short interval to advance.
                delay = min(interval, Self.initialSampleDelay)
                baseline = clock.now
            } else {
                delay = interval
                baseline = started
            }
            do {
                try await clock.sleep(until: baseline.advanced(by: delay))
            } catch {
                return
            }
        }
    }

    private func collect(_ host: HostProfile, using ssh: OpenSSH,
                         coreSamplingID: UUID?, platform: SSHPlatform) async -> Bool {
        do {
            let reading: MetricReading
            if host.kind == .local {
                reading = await localCollector.read()
            } else if platform == .linux {
                reading = try await LinuxMetricsService.read(host, using: ssh, coreSamplingID: coreSamplingID)
            } else {
                reading = try await SSHPlatformMetrics.read(host, using: ssh, platform: platform)
            }
            try Task.checkCancellation()
            if let old = previous, reading.linux?.bootID != old.linux?.bootID
                || (reading.uptime ?? .infinity) < (old.uptime ?? 0) {
                samples.removeAll()
                previous = nil
            }
            let recent = previous.flatMap { old -> MetricReading? in
                guard issue == nil,
                      (0...Self.maximumSampleGap).contains(reading.monotonic - old.monotonic) else { return nil }
                if reading.linux != nil, let now = reading.uptime, let before = old.uptime,
                   now <= before || now - before > Self.maximumSampleGap { return nil }
                return old
            }
            samples.append(reading.sample(after: recent))
            samples.removeAll { !(0...Self.trendDuration).contains(reading.time.timeIntervalSince($0.date)) }
            previous = reading
            issue = nil
            let needsCoreBaseline = reading.linux?.cores.isEmpty == false
                && recent?.linux?.coreSamplingID != coreSamplingID
            return recent != nil && !needsCoreBaseline
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
            return false
        }
    }
}

enum MetricDisplay {
    static func percentage(_ value: Double?) -> String {
        value.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) } ?? "—"
    }

    static func bytes(_ value: UInt64) -> String {
        Int64(clamping: value).formatted(.byteCount(style: .file))
    }

    static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        let formatted = bytes(UInt64(min(value, 1e18)))
        return String(localized: "\(formatted)/s")
    }

    static func uptime(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, (0...3e9).contains(seconds) else { return "—" }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter.string(from: seconds) ?? "—"
    }
}
