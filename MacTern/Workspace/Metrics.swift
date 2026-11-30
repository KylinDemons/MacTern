import Foundation
import Observation

enum LocalMonitorRefreshInterval: Int, CaseIterable {
    case oneSecond = 1
    case twoSeconds = 2
    case fiveSeconds = 5
    case tenSeconds = 10

    var duration: Duration { .seconds(rawValue) }
}

struct MetricSample: Identifiable {
    let date: Date
    let cpuUsage: Double?
    let memoryUsage: Double?
    let diskUsage: Double?
    let memoryUsed: UInt64?
    let memoryTotal: UInt64?
    let diskUsed: UInt64?
    let diskTotal: UInt64?
    let uptime: TimeInterval?
    let receivedPerSecond: Double?
    let sentPerSecond: Double?
    let mac: MacMetricsSample?

    var id: Date { date }
}

struct MetricReading {
    let time = Date()
    let monotonic = ProcessInfo.processInfo.systemUptime
    var cpuTotal: UInt64?
    var cpuIdle: UInt64?
    var memoryUsed: UInt64?
    var memoryTotal: UInt64?
    var diskUsed: UInt64?
    var diskTotal: UInt64?
    var uptime: TimeInterval?
    var received: UInt64?
    var sent: UInt64?
    var mac: MacMetricsReading?

    @MainActor func sample(after previous: MetricReading?) -> MetricSample {
        let total = Self.delta(cpuTotal, previous?.cpuTotal)
        let idle = Self.delta(cpuIdle, previous?.cpuIdle)
        let elapsed = previous.map { monotonic - $0.monotonic } ?? 0
        let rx = Self.delta(received, previous?.received)
        let tx = Self.delta(sent, previous?.sent)
        let cpu: Double?
        if let total, let idle, total > 0, total >= idle {
            cpu = Self.percentage(total - idle, of: total)
        } else {
            cpu = nil
        }
        return MetricSample(date: time, cpuUsage: cpu,
                            memoryUsage: Self.percentage(memoryUsed, of: memoryTotal),
                            diskUsage: Self.percentage(diskUsed, of: diskTotal),
                            memoryUsed: memoryUsed, memoryTotal: memoryTotal,
                            diskUsed: diskUsed, diskTotal: diskTotal,
                            uptime: uptime,
                            receivedPerSecond: elapsed > 0 ? rx.map { Double($0) / elapsed } : nil,
                            sentPerSecond: elapsed > 0 ? tx.map { Double($0) / elapsed } : nil,
                            mac: mac.map { macSample($0, previous: previous?.mac, cpuTicks: total, elapsed: elapsed) })
    }

    @MainActor
    private func macSample(_ current: MacMetricsReading, previous: MacMetricsReading?,
                           cpuTicks: UInt64?, elapsed: TimeInterval) -> MacMetricsSample {
        let disk = MacTrafficCounters.Pair.difference(current.traffic.disk, from: previous?.traffic.disk ?? [:])
        let network = MacTrafficCounters.Pair.difference(current.traffic.network, from: previous?.traffic.network ?? [:])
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
    ) -> ([MacCPUCoreSample], [MacCPUClusterSample]) {
        guard let previous, !current.isEmpty, current.count == previous.count else { return ([], []) }
        let tiers = MacMetricsCollector.cpuCoreTiers(count: current.count)
        guard tiers.count == current.count else { return ([], []) }

        var perTier: [MacCPUCoreTier: [(usage: Double, active: UInt64, total: UInt64)]] = [:]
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

        var cores: [MacCPUCoreSample] = []
        var clusters: [MacCPUClusterSample] = []
        cores.reserveCapacity(current.count)
        for tier in MacCPUCoreTier.allCases {
            guard let group = perTier[tier], !group.isEmpty else { continue }
            var clusterActive: UInt64 = 0
            var clusterTotal: UInt64 = 0
            for (offset, item) in group.enumerated() {
                cores.append(MacCPUCoreSample(tier: tier, indexInTier: offset + 1, usage: item.usage))
                clusterActive += item.active
                clusterTotal += item.total
            }
            let clusterUsage = clusterTotal > 0 ? min(100, Double(clusterActive) * 100 / Double(clusterTotal)) : 0
            clusters.append(MacCPUClusterSample(tier: tier, coreCount: group.count, usage: clusterUsage))
        }
        return (cores, clusters)
    }

    private static func delta(_ a: UInt64?, _ b: UInt64?) -> UInt64? {
        guard let a, let b, a >= b else { return nil }
        return a - b
    }

    private static func percentage(_ used: UInt64?, of total: UInt64?) -> Double? {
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

    func poll(_ host: HostProfile, using ssh: OpenSSH, detailedLocal: Bool = false,
              interval: Duration = .seconds(4)) async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let started = clock.now
            let hasBaseline = await collect(host, using: ssh, detailedLocal: detailedLocal)
            let delay: Duration
            let baseline: ContinuousClock.Instant
            if issue != nil {
                delay = .seconds(15)
                baseline = clock.now
            } else if detailedLocal && !hasBaseline {
                // Publish the first snapshot immediately, then give the counters a short interval to advance.
                delay = min(interval, Self.initialSampleDelay)
                baseline = clock.now
            } else {
                delay = interval
                baseline = detailedLocal ? started : clock.now
            }
            do {
                try await clock.sleep(until: baseline.advanced(by: delay))
            } catch {
                return
            }
        }
    }

    private func collect(_ host: HostProfile, using ssh: OpenSSH, detailedLocal: Bool) async -> Bool {
        do {
            let reading: MetricReading
            if host.kind == .local {
                reading = await localCollector.read(detailed: detailedLocal)
            } else {
                reading = try await MetricsService.read(host, using: ssh)
            }
            try Task.checkCancellation()
            let recent = previous.flatMap {
                (0...Self.maximumSampleGap).contains(reading.monotonic - $0.monotonic) ? $0 : nil
            }
            let sample = reading.sample(after: recent)
            samples.append(sample)
            if detailedLocal {
                samples.removeAll { !(0...Self.trendDuration).contains(reading.time.timeIntervalSince($0.date)) }
            } else if samples.count > 120 {
                samples.removeFirst(samples.count - 120)
            }
            previous = reading
            issue = nil
            return recent != nil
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

enum MetricsService {
    static func read(_ host: HostProfile, using ssh: OpenSSH) async throws -> MetricReading {
        return try decodeLinux(await ssh.run(
            linuxCommand, on: host,
            unavailableMessage: String(localized: "Live monitoring requires a Linux host with procfs.")
        ))
    }

    static let linuxCommand = #"""
    export LC_ALL=C
    if [ ! -r /proc/stat ] || [ ! -r /proc/meminfo ]; then
        exit 64
    fi
    awk '/^cpu / { total=0; for (i=2; i<=9 && i<=NF; i++) total+=$i; printf "cpu_total %.0f\ncpu_idle %.0f\n",total,$5+$6; exit }' /proc/stat
    awk '
    /^MemTotal:/ {t=$2}
    /^MemAvailable:/ {a=$2; found=1}
    /^MemFree:/ {f=$2}
    /^Buffers:/ {b=$2}
    /^Cached:/ {c=$2}
    END {
        if (!found) a=f+b+c
        if (t>0) printf "mem_total %.0f\nmem_used %.0f\n",t*1024,(t-a)*1024
    }' /proc/meminfo
    awk 'NR==1 {print "uptime", $1}' /proc/uptime 2>/dev/null
    df -Pk / 2>/dev/null | awk 'NR==2 {printf "disk_total %.0f\ndisk_used %.0f\n",$2*1024,$3*1024}'
    awk -F: 'NR>2 && $1 !~ /^[[:space:]]*lo$/ {
        sub(/^[[:space:]]+/, "", $2); split($2,n,/[[:space:]]+/); rx+=n[1]; tx+=n[9];
    } END {printf "rx %.0f\ntx %.0f\n",rx,tx}' /proc/net/dev 2>/dev/null
    """#

    static func decodeLinux(_ output: String) throws -> MetricReading {
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        func value(_ key: String) -> UInt64? { fields[key].flatMap(UInt64.init) }
        guard let cpuTotal = value("cpu_total"), let cpuIdle = value("cpu_idle"),
              let memoryTotal = value("mem_total"), let memoryUsed = value("mem_used") else {
            throw MacTernError(message: String(localized: "The host returned an incomplete Linux metrics sample."))
        }
        return MetricReading(cpuTotal: cpuTotal, cpuIdle: cpuIdle, memoryUsed: memoryUsed, memoryTotal: memoryTotal,
                             diskUsed: value("disk_used"), diskTotal: value("disk_total"),
                             uptime: fields["uptime"].flatMap(Double.init), received: value("rx"), sent: value("tx"))
    }

}
