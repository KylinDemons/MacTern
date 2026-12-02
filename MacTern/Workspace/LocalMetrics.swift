import CoreML
import Darwin
import Foundation
import IOKit
import IOKit.ps
import Metal

struct MacMemory {
    let apps: UInt64
    let wired: UInt64
    let compressed: UInt64
    let cached: UInt64
    let free: UInt64
    let pressure: Int32?

    var used: UInt64 { apps + wired + compressed }
}

struct MacGPU {
    let name: String
    let active: Double?
    let memory: UInt64?
}

struct MacBattery {
    let level: Double?
    let charging: Bool?
    let externalPower: Bool?
    let systemWatts: Double?
    let health: Double?
    let cycles: UInt64?
}

enum MacBatteryState {
    case unavailable
    case absent
    case present(MacBattery)

    var reading: MacBattery? {
        if case .present(let battery) = self { return battery }
        return nil
    }
}

enum MacCPUCoreTier: String, Hashable, CaseIterable, Sendable {
    case superCore = "Super"
    case performance = "Performance"
    case efficiency = "Efficiency"
    case general = "General"
}

struct MacCPUTick: Sendable {
    let user: UInt32
    let system: UInt32
    let idle: UInt32
}

struct MacCPUCoreSample: Sendable {
    let tier: MacCPUCoreTier
    let indexInTier: Int
    let usage: Double
}

struct MacCPUClusterSample: Sendable {
    let tier: MacCPUCoreTier
    let coreCount: Int
    let usage: Double
}

struct MacLoadAverages: Sendable {
    let one: Double
    let five: Double
    let fifteen: Double
}

struct MacMetricsReading {
    var cpuUser: UInt64?
    var cpuSystem: UInt64?
    var cpuCoreTicks: [MacCPUTick] = []
    var memory: MacMemory?
    var traffic = MacTrafficCounters()
    var gpu: MacGPU?
    var neural = NeuralSample()
    var neuralCores: Int?
    var battery = MacBatteryState.unavailable
    var fanSpeeds: [Double?]?
    var cores = 0
    var loadAverages: MacLoadAverages?
}

struct MacMetricsSample {
    let reading: MacMetricsReading
    let cpuUser: Double?
    let cpuSystem: Double?
    let cpuCores: [MacCPUCoreSample]
    let cpuClusters: [MacCPUClusterSample]
    let diskRead: Double?
    let diskWrite: Double?
    let download: Double?
    let upload: Double?
}

actor MacMetricsCollector {
    private lazy var ioReport = MonitorIOReport()

    func read(detailed: Bool = true) -> MetricReading {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let processInfo = ProcessInfo.processInfo
        var reading = MetricReading(uptime: processInfo.systemUptime)
        var local = MacMetricsReading()
        var cpu = host_cpu_load_info()
        var cpuCount = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let cpuStatus = withUnsafeMutablePointer(to: &cpu) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &cpuCount)
            }
        }
        if cpuStatus == KERN_SUCCESS {
            let (user, system, idle, nice) = cpu.cpu_ticks
            let userAndNice = UInt64(user) + UInt64(nice)
            reading.cpuTotal = userAndNice + UInt64(system) + UInt64(idle)
            reading.cpuIdle = UInt64(idle)
            local.cpuUser = userAndNice
            local.cpuSystem = UInt64(system)
        }
        let total = processInfo.physicalMemory
        if let vm = Self.vmStats(host) {
            reading.memoryTotal = total
            if detailed {
                local.memory = Self.memory(vm, total: total)
                reading.memoryUsed = local.memory?.used
            } else {
                let reclaimable = Self.reclaimableMemoryBytes(vm)
                reading.memoryUsed = total - min(total, reclaimable)
            }
        }
        if let volume = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(
            forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
           let size = volume.volumeTotalCapacity, let available = volume.volumeAvailableCapacity,
           size > 0, available >= 0 {
            reading.diskTotal = UInt64(size)
            reading.diskUsed = UInt64(size - min(size, available))
        }
        guard detailed else { return reading }
        local.loadAverages = Self.loadAverages()
        local.cores = processInfo.activeProcessorCount
        local.cpuCoreTicks = Self.cpuCoreTicks(host)
        local.traffic = MacTrafficCounters.read()
        local.gpu = Self.gpu()
        if let ioReport {
            local.neural = ioReport.read(at: processInfo.systemUptime)
        }
        local.neuralCores = Self.neuralCores
        local.battery = Self.battery()
        local.fanSpeeds = Self.fanSpeeds()
        reading.mac = local
        return reading
    }

    private static func vmStats(_ host: host_t) -> vm_statistics64? {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        return status == KERN_SUCCESS ? vm : nil
    }

    static func availableMemoryBytes() -> UInt64? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        return vmStats(host).map(reclaimableMemoryBytes)
    }

    private static func reclaimableMemoryBytes(_ vm: vm_statistics64) -> UInt64 {
        (UInt64(vm.free_count) + UInt64(vm.inactive_count)) * UInt64(vm_kernel_page_size)
    }

    static func memoryPressureLevel() -> Int32? {
        var pressure: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let status = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0)
        return status == 0 ? pressure : nil
    }

    private static func memory(_ vm: vm_statistics64, total: UInt64) -> MacMemory {
        let page = UInt64(vm_kernel_page_size)
        let wired = min(total, UInt64(vm.wire_count) * page)
        let compressed = min(total - wired, UInt64(vm.compressor_page_count) * page)
        let anonymous = UInt64(vm.internal_page_count)
        let apps = min(total - wired - compressed, (anonymous - min(anonymous, UInt64(vm.purgeable_count))) * page)
        let available = total - wired - compressed - apps
        let freePages = UInt64(vm.free_count)
        let free = min(available, (freePages - min(freePages, UInt64(vm.speculative_count))) * page)

        return MacMemory(apps: apps, wired: wired, compressed: compressed, cached: available - free, free: free,
                         pressure: memoryPressureLevel())
    }

    private static func gpu() -> MacGPU? {
        let devices = ioServices("IOAccelerator").compactMap { entry -> MacGPU? in
            let stats = ioProperty(entry, "PerformanceStatistics") as? [String: NSNumber]
            guard let name = ioProperty(entry, "model") as? String ?? defaultGPUName else { return nil }
            let load = stats?["Device Utilization %"]?.doubleValue ?? stats?["GPU Activity(%)"]?.doubleValue
            let memory = stats?["In use system memory"] ?? stats?["vramUsedBytes"] ?? stats?["VRAM,usedBytes"]
            return MacGPU(name: name, active: load.flatMap { (0...100).contains($0) ? $0 : nil },
                          memory: memory?.uint64Value)
        }
        if devices.isEmpty { return defaultGPUName.map { MacGPU(name: $0, active: nil, memory: nil) } }
        return devices.max { ($0.active ?? -1) < ($1.active ?? -1) }
    }

    private static let defaultGPUName = MTLCreateSystemDefaultDevice()?.name
    private static let neuralCores = MLComputeDevice.allComputeDevices.compactMap { device -> Int? in
        guard case .neuralEngine(let engine) = device else { return nil }
        return engine.totalCoreCount
    }.first

    private struct PerfLevel {
        let tier: MacCPUCoreTier
        let count: Int
    }

    private static let cachedCoreTiers = resolveCoreTiers(count: ProcessInfo.processInfo.activeProcessorCount)

    static func cpuCoreTiers(count: Int) -> [MacCPUCoreTier] {
        guard count > 0 else { return [] }
        if count == cachedCoreTiers.count { return cachedCoreTiers }
        return resolveCoreTiers(count: count)
    }

    private static func loadAverages() -> MacLoadAverages? {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) == 3, loads.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        return MacLoadAverages(one: loads[0], five: loads[1], fifteen: loads[2])
    }

    private static func cpuCoreTicks(_ host: host_t) -> [MacCPUTick] {
        var processorCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let status = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &processorCount, &info, &infoCount)
        guard status == KERN_SUCCESS, let info else { return [] }
        defer {
            let byteCount = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
        }
        let stride = Int(CPU_STATE_MAX)
        let count = min(Int(processorCount), Int(infoCount) / stride)
        return (0..<count).map { index in
            let base = index * stride
            let user = UInt32(bitPattern: info[base + Int(CPU_STATE_USER)])
            let nice = UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])
            let system = UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)])
            let idle = UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)])
            return MacCPUTick(user: user &+ nice, system: system, idle: idle)
        }
    }

    private static func resolveCoreTiers(count: Int) -> [MacCPUCoreTier] {
        guard count > 0 else { return [] }
        let levels = perfLevels()
        guard levels.count > 1, levels.reduce(0, { $0 + $1.count }) == count else {
            return Array(repeating: .general, count: count)
        }
        if let mapped = deviceTreeCoreTiers(count: count, levels: levels) {
            return mapped
        }
        var fallback: [MacCPUCoreTier] = []
        fallback.reserveCapacity(count)
        for level in levels.reversed() {
            fallback.append(contentsOf: repeatElement(level.tier, count: level.count))
        }
        return fallback
    }

    private static func perfLevels() -> [PerfLevel] {
        guard let count = sysctlInt("hw.nperflevels"), count > 1 else { return [] }
        var result: [PerfLevel] = []
        for level in 0..<count {
            let prefix = "hw.perflevel\(level)"
            guard let cores = sysctlInt("\(prefix).logicalcpu"), cores >= 0 else { return [] }
            if cores == 0 { continue }
            let tier: MacCPUCoreTier
            switch sysctlString("\(prefix).name") {
            case "Super": tier = .superCore
            case "Performance": tier = .performance
            case "Efficiency": tier = .efficiency
            default: return []
            }
            result.append(PerfLevel(tier: tier, count: cores))
        }
        return result
    }

    private static func deviceTreeCoreTiers(count: Int, levels: [PerfLevel]) -> [MacCPUCoreTier]? {
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return nil }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var codes: [Int: String] = [:]
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            guard let rawType = ioProperty(entry, "cluster-type") as? Data else { continue }
            let code = String(decoding: rawType.prefix { $0 != 0 }, as: UTF8.self).uppercased()
            guard !code.isEmpty else { continue }
            let cpuID: Int?
            if let data = ioProperty(entry, "logical-cpu-id") as? Data, data.count >= 4 {
                let value = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                cpuID = Int(UInt32(littleEndian: value))
            } else if let number = ioProperty(entry, "logical-cpu-id") as? NSNumber {
                cpuID = number.intValue
            } else {
                var nameBuffer = [CChar](repeating: 0, count: 128)
                if IORegistryEntryGetName(entry, &nameBuffer) == KERN_SUCCESS {
                    let name = String(cString: nameBuffer)
                    cpuID = name.hasPrefix("cpu") ? Int(name.dropFirst(3)) : nil
                } else {
                    cpuID = nil
                }
            }
            if let cpuID, (0..<count).contains(cpuID) {
                codes[cpuID] = code
            }
        }
        guard codes.count == count else { return nil }

        let available = Set(levels.map(\.tier))
        var mapped: [MacCPUCoreTier] = []
        mapped.reserveCapacity(count)
        for index in 0..<count {
            guard let code = codes[index] else { return nil }
            let tier: MacCPUCoreTier?
            switch code {
            case "E":
                tier = available.contains(.efficiency) ? .efficiency : nil
            case "P":
                if available.contains(.performance) {
                    tier = .performance
                } else if levels.count == 2, available.contains(.superCore) {
                    tier = .superCore
                } else {
                    tier = nil
                }
            case "S", "M":
                tier = available.contains(.superCore) ? .superCore : nil
            default:
                tier = nil
            }
            guard let tier else { return nil }
            mapped.append(tier)
        }
        for level in levels {
            guard mapped.filter({ $0 == level.tier }).count == level.count else { return nil }
        }
        return mapped
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0,
              size == MemoryLayout<Int32>.size else { return nil }
        return Int(value)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, (2...4096).contains(size) else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0, size > 1 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    private static func battery() -> MacBatteryState {
        let batteries = ioServices("AppleSmartBattery")
        let battery = batteries.first { (ioProperty($0, "BatteryInstalled") as? Bool) != false }
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let sources = info.flatMap { info in
            (IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef])?
                .map { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        }
        return withExtendedLifetime(batteries) { batteryState(sources: sources, service: battery) }
    }

    static func batteryState(sources: [[String: Any]?]?, service: io_service_t?) -> MacBatteryState {
        let source = sources?.compactMap { $0 }.first {
            $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType && ($0[kIOPSIsPresentKey] as? Bool) != false
        }
        guard service != nil || source != nil else {
            return sources?.allSatisfy { $0?[kIOPSTypeKey] as? String != nil } == true ? .absent : .unavailable
        }
        func get(_ key: String) -> NSNumber? {
            service.flatMap { ioProperty($0, key) as? NSNumber }
        }
        let telemetry = service.flatMap { ioProperty($0, "PowerTelemetryData") as? [String: NSNumber] }
        let onAC = (source?[kIOPSPowerSourceStateKey] as? String).map { $0 == kIOPSACPowerValue }
            ?? get("ExternalConnected")?.boolValue
        let charging = (source?[kIOPSIsChargingKey] as? Bool) ?? get("IsCharging")?.boolValue
        let current = (source?[kIOPSCurrentCapacityKey] as? NSNumber) ?? get("CurrentCapacity")
        let maximum = (source?[kIOPSMaxCapacityKey] as? NSNumber) ?? get("MaxCapacity")
        let batteryData = service.flatMap { ioProperty($0, "BatteryData") as? [String: Any] }
        let design = get("DesignCapacity") ?? batteryData?["DesignCapacity"] as? NSNumber
        let full = get("AppleRawMaxCapacity") ?? batteryData?["FullChargeCapacity"] as? NSNumber
            ?? batteryData?["AppleRawMaxCapacity"] as? NSNumber
        let systemWatts = telemetry?["SystemLoad"].map { $0.doubleValue / 1000 }
        let voltage = get("Voltage")?.doubleValue
        let amperage = get("Amperage")?.int64Value
        let batteryWatts = voltage.flatMap { voltage in amperage.map { voltage * Double($0) / 1e6 } }
        func ratio(_ numerator: NSNumber?, _ denominator: NSNumber?) -> Double? {
            guard let numerator, let denominator, denominator.doubleValue > 0, numerator.doubleValue >= 0 else { return nil }
            return min(100, 100 * numerator.doubleValue / denominator.doubleValue)
        }
        return .present(MacBattery(
            level: ratio(current, maximum), charging: charging, externalPower: onAC,
            systemWatts: systemWatts.flatMap { (0...1000).contains($0) ? $0 : nil }
                ?? batteryWatts.flatMap { onAC == false && $0 < 0 ? -$0 : nil },
            health: ratio(full, design), cycles: get("CycleCount")?.uint64Value
        ))
    }

    private static func fanSpeeds() -> [Double?]? {
        let services = ioServices("AppleSMC")
        guard let service = services.first else { return nil }
        var connection: io_connect_t = 0
        let status = withExtendedLifetime(services) { IOServiceOpen(service, mach_task_self_, 0, &connection) }
        guard status == KERN_SUCCESS else { return nil }
        defer { IOServiceClose(connection) }
        guard let count = readSMC("FNum", from: connection).flatMap(Int.init(exactly:)),
              (0...9).contains(count) else { return nil }
        return (0..<count).map { readSMC("F\($0)Ac", from: connection) }
    }

    // AppleSMC's read-only key-info and key-data messages use an 80-byte record.
    private static func readSMC(_ key: String, from connection: io_connect_t) -> Double? {
        var input = [UInt8](repeating: 0, count: 80)
        var output = input
        input.replaceSubrange(0..<4, with: key.utf8.reversed())
        input[42] = 9
        func exchange() -> Bool {
            var size = output.count
            let status = IOConnectCallStructMethod(connection, 2, &input, input.count, &output, &size)
            return status == KERN_SUCCESS && size == 80 && output[40] == 0
        }
        guard exchange() else { return nil }
        let type = String(decoding: output[32..<36].reversed(), as: UTF8.self)
        input.replaceSubrange(28..<32, with: output[28..<32])
        input[42] = 5
        guard exchange() else { return nil }
        switch type {
        case "ui8 ": return Double(output[48])
        case "fpe2": return Double(UInt16(output[48]) * 256 + UInt16(output[49])) / 4
        case "flt ":
            let bits = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(output[48 + $1]) << ($1 * 8)) }
            let value = Double(Float(bitPattern: bits))
            return (0...30_000).contains(value) ? value : nil
        default: return nil
        }
    }
}

// Iterators own their entries. The wrapper keeps them alive for the entire property read.
final class IOServiceEntries: Sequence {
    private let entries: [io_service_t]
    init(_ entries: [io_service_t]) { self.entries = entries }
    deinit { for entry in entries { IOObjectRelease(entry) } }
    var first: io_service_t? { entries.first }
    func makeIterator() -> AnyIterator<io_service_t> {
        var index = 0
        return AnyIterator {
            guard index < self.entries.count else { return nil }
            defer { index += 1 }
            return self.entries[index]
        }
    }
}

func ioServices(_ name: String) -> IOServiceEntries {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS else {
        return IOServiceEntries([])
    }
    defer { IOObjectRelease(iterator) }
    var entries: [io_service_t] = []
    var entry = IOIteratorNext(iterator)
    while entry != 0 {
        entries.append(entry)
        entry = IOIteratorNext(iterator)
    }
    return IOServiceEntries(entries)
}

func ioProperty(_ entry: io_registry_entry_t, _ name: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}
