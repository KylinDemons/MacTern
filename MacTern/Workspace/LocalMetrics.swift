import AppKit
import AudioToolbox
import CoreAudio
import CoreBluetooth
import CoreML
import Darwin
import IOBluetooth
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
    let swapUsed: UInt64?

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
    let minutesRemaining: Int?
    let systemWatts: Double?
    let health: Double?
    let cycles: UInt64?
}

struct MacSound {
    let device: String?
    let volume: Double?
    let muted: Bool?
}

struct MacBluetooth {
    let enabled: Bool
    let connected: Int?
}

struct MacProcessCounter {
    let start: UInt64
    let footprint: UInt64
    let energy: UInt64
    let parent: pid_t?
}

struct MacAppMetric: Identifiable {
    let id: String
    let name: String
    var memory: Double = 0
    var power: Double = 0
}

struct MacMetricsReading {
    var cpuUser: UInt64?
    var cpuSystem: UInt64?
    var memory: MacMemory?
    var traffic = MacTrafficCounters()
    var gpu: MacGPU?
    var neural = NeuralSample()
    var neuralCores: Int?
    var battery: MacBattery?
    var fans: Int?
    var fanSpeeds: [Double] = []
    var sound: MacSound?
    var bluetooth: MacBluetooth?
    var thermal: ProcessInfo.ThermalState = .nominal
    var cores = 0
    var loadAverage: Double?
    var processes: [pid_t: MacProcessCounter] = [:]
}

struct MacMetricsSample {
    let reading: MacMetricsReading
    let cpuUser: Double?
    let cpuSystem: Double?
    let diskRead: Double?
    let diskWrite: Double?
    let download: Double?
    let upload: Double?
    let apps: [MacAppMetric]
    let appPowerAvailable: Bool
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
                let reclaimable = (UInt64(vm.free_count) + UInt64(vm.inactive_count)) * UInt64(vm_kernel_page_size)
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
        var load: Double = 0
        if getloadavg(&load, 1) == 1 { local.loadAverage = load }
        local.cores = processInfo.activeProcessorCount
        local.thermal = processInfo.thermalState
        local.traffic = MacTrafficCounters.read()
        local.gpu = Self.gpu()
        local.neural = ioReport?.read(at: reading.monotonic) ?? NeuralSample()
        local.neuralCores = Self.neuralCores
        local.battery = Self.battery()
        (local.fans, local.fanSpeeds) = Self.fans()
        local.sound = Self.sound()
        if CBManager.authorization == .allowedAlways, let controller = IOBluetoothHostController.default() {
            local.bluetooth = MacBluetooth(
                enabled: controller.powerState == kBluetoothHCIPowerStateON,
                connected: (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice])?.filter { $0.isConnected() }.count
            )
        }
        local.processes = Self.processes()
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

    private static func memory(_ vm: vm_statistics64, total: UInt64) -> MacMemory {
        let page = UInt64(vm_kernel_page_size)
        let wired = min(total, UInt64(vm.wire_count) * page)
        let compressed = min(total - wired, UInt64(vm.compressor_page_count) * page)
        let anonymous = UInt64(vm.internal_page_count)
        let apps = min(total - wired - compressed, (anonymous - min(anonymous, UInt64(vm.purgeable_count))) * page)
        let available = total - wired - compressed - apps
        let freePages = UInt64(vm.free_count)
        let free = min(available, (freePages - min(freePages, UInt64(vm.speculative_count))) * page)

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let swapResult = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        var pressure: Int32 = 0
        var pressureSize = MemoryLayout<Int32>.size
        let pressureResult = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0)
        return MacMemory(apps: apps, wired: wired, compressed: compressed, cached: available - free, free: free,
                         pressure: pressureResult == 0 ? pressure : nil, swapUsed: swapResult == 0 ? swap.xsu_used : nil)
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

    private static func battery() -> MacBattery? {
        let batteries = ioServices("AppleSmartBattery")
        let battery = batteries.first
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let source = info.flatMap { info in
            (IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef])?
                .compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
                .first { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
        }
        guard battery != nil || source != nil else { return nil }
        func get(_ key: String) -> NSNumber? {
            battery.flatMap { ioProperty($0, key) as? NSNumber }
        }
        let telemetry = battery.flatMap { ioProperty($0, "PowerTelemetryData") as? [String: NSNumber] }
        let onAC = (source?[kIOPSPowerSourceStateKey] as? String).map { $0 == kIOPSACPowerValue }
            ?? get("ExternalConnected")?.boolValue
        let charging = (source?[kIOPSIsChargingKey] as? Bool) ?? get("IsCharging")?.boolValue
        let current = (source?[kIOPSCurrentCapacityKey] as? NSNumber) ?? get("CurrentCapacity")
        let maximum = (source?[kIOPSMaxCapacityKey] as? NSNumber) ?? get("MaxCapacity")
        let remainingKey = charging == true ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
        let minutes = (source?[remainingKey] as? NSNumber)?.intValue ?? get("TimeRemaining")?.intValue
        let batteryData = battery.flatMap { ioProperty($0, "BatteryData") as? [String: Any] }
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
        return MacBattery(level: ratio(current, maximum), charging: charging, externalPower: onAC,
                          minutesRemaining: minutes.flatMap { (1..<1200).contains($0) ? $0 : nil },
                          systemWatts: systemWatts.flatMap { (0...1000).contains($0) ? $0 : nil }
                              ?? batteryWatts.flatMap { onAC == false && $0 < 0 ? -$0 : nil },
                          health: ratio(full, design), cycles: get("CycleCount")?.uint64Value)
    }

    private static func sound() -> MacSound? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let device = audioProperty(system, kAudioHardwarePropertyDefaultOutputDevice,
                                         kAudioObjectPropertyScopeGlobal, initial: AudioDeviceID(0)),
              device != kAudioObjectUnknown else { return nil }
        let name = audioProperty(device, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal,
                                 initial: Optional<CFString>.none).flatMap { $0 } as String?
        let scope = kAudioDevicePropertyScopeOutput
        let volume = audioProperty(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope, initial: Float32(0))
            ?? audioProperty(device, kAudioDevicePropertyVolumeScalar, scope, initial: Float32(0))
        let mute = audioProperty(device, kAudioDevicePropertyMute, scope, initial: UInt32(0))
        return MacSound(device: name, volume: volume.map { Double($0) * 100 }, muted: mute.map { $0 != 0 })
    }

    private static func audioProperty<T>(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                         _ scope: AudioObjectPropertyScope, initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) { buffer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffer.baseAddress!)
        }
        return status == noErr ? value : nil
    }

    private static func processes() -> [pid_t: MacProcessCounter] {
        let available = proc_listallpids(nil, 0)
        guard available > 0 else { return [:] }
        var ids = [pid_t](repeating: 0, count: Int(available) + 64)
        let actual = ids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        var counters: [pid_t: MacProcessCounter] = [:]
        for pid in ids.prefix(max(0, Int(actual))) where pid > 0 {
            var info = rusage_info_v6()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
            }
            if status == 0, info.ri_proc_start_abstime > 0 {
                var process = proc_bsdshortinfo()
                let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
                let parent = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &process, size) == size
                    ? pid_t(exactly: process.pbsi_ppid) : nil
                counters[pid] = MacProcessCounter(start: info.ri_proc_start_abstime, footprint: info.ri_phys_footprint,
                                                  energy: info.ri_energy_nj, parent: parent)
            }
        }
        return counters
    }

    private static func fans() -> (Int?, [Double]) {
        let services = ioServices("AppleSMC")
        guard let service = services.first else { return (nil, []) }
        var connection: io_connect_t = 0
        let status = withExtendedLifetime(services) { IOServiceOpen(service, mach_task_self_, 0, &connection) }
        guard status == KERN_SUCCESS else { return (nil, []) }
        defer { IOServiceClose(connection) }
        guard let count = readSMC("FNum", from: connection), (0...9).contains(count) else { return (nil, []) }
        return (Int(count), (0..<Int(count)).compactMap { readSMC("F\($0)Ac", from: connection) })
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
