import Foundation

struct LinuxMemory {
    let available: UInt64
    let cached: UInt64?
    let swapUsed: UInt64?
}

struct LinuxMetricsSample {
    struct Interface {
        let counters: TrafficCounterPair
        let download: Double?
        let upload: Double?
    }

    let cpuUser: Double?
    let cpuSystem: Double?
    let coreSamplingID: UUID?
    let cores: [CPUCoreSample]
    let loads: LoadAverages?
    let memory: LinuxMemory
    let disks: [LinuxDiskID: LinuxDiskSample]
    let interfaces: [String: Interface]
    let defaultInterface: String?
    let gpus: [LinuxGPU]
}

struct LinuxMetricsReading {
    struct CPUTicks {
        let total: UInt64
        let idle: UInt64
        let user: UInt64
        let system: UInt64
    }

    let bootID: String?
    let cpu: CPUTicks
    let coreSamplingID: UUID?
    let cores: [Int: CPUTicks]
    let loads: LoadAverages?
    let memory: LinuxMemory
    let disks: [LinuxDiskID: LinuxDiskReading]
    let interfaces: [String: TrafficCounterPair]
    let defaultInterface: String?
    let gpus: [LinuxGPU]

    func sample(after previous: Self?, cpuTicks: UInt64?, elapsed: TimeInterval) -> LinuxMetricsSample {
        func rate(_ delta: UInt64?) -> Double? {
            guard let delta, elapsed > 0 else { return nil }
            return Double(delta) / elapsed
        }
        var diskSamples: [LinuxDiskID: LinuxDiskSample] = [:]
        for (id, reading) in disks {
            diskSamples[id] = reading.sample(after: previous?.disks[id], elapsed: elapsed)
        }
        var network: [String: LinuxMetricsSample.Interface] = [:]
        for (name, counters) in interfaces {
            let old = previous?.interfaces[name]
            network[name] = .init(counters: counters,
                                  download: rate(MetricReading.delta(counters.input, old?.input)),
                                  upload: rate(MetricReading.delta(counters.output, old?.output)))
        }
        let previousCores = previous.flatMap { $0.coreSamplingID == coreSamplingID ? $0.cores : nil }
        let coreSamples = cores.sorted { $0.key < $1.key }.map { id, ticks in
            let old = previousCores?[id]
            let total = MetricReading.delta(ticks.total, old?.total)
            let idle = MetricReading.delta(ticks.idle, old?.idle)
            return CPUCoreSample(tier: .general, indexInTier: id,
                                 usage: MetricReading.percentage(MetricReading.delta(total, idle), of: total))
        }
        return LinuxMetricsSample(
            cpuUser: MetricReading.percentage(MetricReading.delta(cpu.user, previous?.cpu.user), of: cpuTicks),
            cpuSystem: MetricReading.percentage(MetricReading.delta(cpu.system, previous?.cpu.system), of: cpuTicks),
            coreSamplingID: coreSamplingID, cores: coreSamples, loads: loads, memory: memory, disks: diskSamples,
            interfaces: network, defaultInterface: defaultInterface, gpus: gpus
        )
    }
}

enum LinuxMetricsService {
    static func read(_ host: HostProfile, using ssh: OpenSSH, coreSamplingID: UUID?) async throws -> MetricReading {
        let command = "sh -c " + RemoteFileShell.quote(script) + " mactern-metrics " + (coreSamplingID == nil ? "0" : "1")
        return try decode(await ssh.run(command, on: host,
                                        unavailableMessage: String(localized: "Live monitoring requires a Linux host with procfs.")),
                          coreSamplingID: coreSamplingID)
    }

    static let script = #"""
    export LC_ALL=C
    [ -r /proc/stat ] && [ -r /proc/meminfo ] || exit 64
    boot_id=
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        read -r boot_id < /proc/sys/kernel/random/boot_id || boot_id=
    fi
    awk -v include_cores="${1:-0}" -v boot_id="$boot_id" '
        (/^cpu / || (include_cores && /^cpu[0-9]+ /)) && NF >= 5 {
            user=$2+$3; kernel=$4+$7+$8; idle=$5+$6
            printf "%s %.0f %.0f %.0f %.0f\n",$1,user+kernel+idle+$9,idle,user,kernel
            if (!include_cores && boot_id != "") exit
        }
        /^btime / { if (boot_id == "") print; exit }
    ' /proc/stat
    if [ -n "$boot_id" ]; then
        printf 'boot_id %s\n' "$boot_id"
    fi
    awk '/^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SwapTotal|SwapFree):/ {print $1,$2}' /proc/meminfo
    awk 'NR==1 {print "uptime",$1}' /proc/uptime 2>/dev/null
    awk 'NR==1 {print "load",$1,$2,$3}' /proc/loadavg 2>/dev/null
    \#(LinuxDiskReading.remoteProbe)
    awk -F: 'NR>2 {
        name=$1; sub(/^[[:space:]]+/, "", name)
        sub(/^[[:space:]]+/, "", $2); split($2,n,/[[:space:]]+/)
        if (name!="lo") print "net",name,n[1],n[9]
    }' /proc/net/dev 2>/dev/null
    awk '$1=="00000000000000000000000000000000" && $2=="00" && $NF!="lo" && (!found || $6<metric) {
        name=$NF; metric=$6; found=1
    } END {if (found) print "route",name}' /proc/net/ipv6_route 2>/dev/null
    awk '$2=="00000000" && $8=="00000000" && (!found || $7+0<metric) {name=$1; metric=$7+0; found=1}
        END {if (found) print "route",name}' /proc/net/route 2>/dev/null
    \#(LinuxGPUProbe.script)
    exit 0
    """#

    static func decode(_ output: String, coreSamplingID: UUID?) throws -> MetricReading {
        var cpu: LinuxMetricsReading.CPUTicks?
        var cores: [Int: LinuxMetricsReading.CPUTicks] = [:]
        var memory: [Substring: UInt64] = [:]
        var loads: LoadAverages?
        var uptime: Double?
        var bootID: String?
        var diskRecords: [Substring] = []
        var interfaces: [String: TrafficCounterPair] = [:]
        var route: String?
        var gpus: [LinuxGPU] = []

        func bytes(_ number: Substring, unit: UInt64 = 1024) -> UInt64? {
            guard let count = UInt64(number) else { return nil }
            let (result, overflow) = count.multipliedReportingOverflow(by: unit)
            return overflow ? nil : result
        }
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let key = parts.first, parts.count >= 2 else { continue }
            if key.hasPrefix("cpu"), parts.count == 5,
               let total = UInt64(parts[1]), let idle = UInt64(parts[2]), idle <= total,
               let user = UInt64(parts[3]), let system = UInt64(parts[4]) {
                let ticks = LinuxMetricsReading.CPUTicks(total: total, idle: idle, user: user, system: system)
                if key == "cpu" { cpu = ticks }
                else if coreSamplingID != nil, let id = Int(key.dropFirst(3)), id >= 0 { cores[id] = ticks }
            } else if key.hasSuffix(":") {
                memory[key] = bytes(parts[1])
            } else {
                switch key {
                case "boot_id", "btime": bootID = String(parts[1])
                case "uptime": uptime = Double(parts[1]).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                case "load" where parts.count == 4:
                    let values = parts.dropFirst().compactMap { Double($0) }.filter { $0.isFinite && $0 >= 0 }
                    if values.count == 3 { loads = LoadAverages(one: values[0], five: values[1], fifteen: values[2]) }
                case "disk":
                    diskRecords.append(line.dropFirst(key.count + 1))
                case "net":
                    if parts.count == 4, let input = UInt64(parts[2]), let output = UInt64(parts[3]) {
                        interfaces[String(parts[1])] = .init(input: input, output: output)
                    }
                case "route": route = String(parts[1])
                default:
                    if let vendor = LinuxGPU.Vendor(recordType: key),
                       let gpu = LinuxGPU(record: line.dropFirst(key.count + 1), vendor: vendor, hasSensors: key != "gpu") {
                        gpus.append(gpu)
                    }
                }
            }
        }
        guard let cpu, let total = memory["MemTotal:"], total > 0,
              let available = memory["MemAvailable:"] ?? memory["MemFree:"].map({ free in
                  // Older kernels omit MemAvailable. Cap each term at remaining RAM.
                  let free = min(free, total)
                  let buffers = min(memory["Buffers:"] ?? 0, total - free)
                  return free + buffers + min(memory["Cached:"] ?? 0, total - free - buffers)
              }), available <= total else {
            throw MacTernError(message: String(localized: "The host returned an incomplete Linux metrics sample."))
        }
        let linux = LinuxMetricsReading(
            bootID: bootID, cpu: cpu, coreSamplingID: coreSamplingID, cores: cores, loads: loads,
            memory: LinuxMemory(available: available, cached: memory["Cached:"],
                                swapUsed: MetricReading.delta(memory["SwapTotal:"], memory["SwapFree:"])),
            disks: LinuxDiskReading.decode(diskRecords), interfaces: interfaces, defaultInterface: route, gpus: gpus
        )
        return MetricReading(cpuTotal: cpu.total, cpuIdle: cpu.idle, memoryUsed: total - available, memoryTotal: total,
                             uptime: uptime, linux: linux)
    }
}
