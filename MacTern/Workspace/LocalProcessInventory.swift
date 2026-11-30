import Darwin
import Foundation
import IOKit

struct LocalProcess: Identifiable, Codable, Sendable {
    struct ID: Hashable, Codable, Sendable {
        let pid: pid_t
        let startedSeconds: Int
        let startedMicroseconds: Int32

        init(_ process: extern_proc) {
            pid = process.p_pid
            startedSeconds = process.p_un.__p_starttime.tv_sec
            startedMicroseconds = process.p_un.__p_starttime.tv_usec
        }
    }

    enum Kind: String, Codable, Sendable {
        case apple = "Apple"
        case intel = "Intel"
    }

    let id: ID
    let name: String
    let user: String
    let kind: Kind?
    let memory: UInt64?
    let threads: Int32?
    let cpu: Double?
    let gpu: Double?

    var pid: pid_t { id.pid }
    var canTerminate: Bool { pid > 1 }
    var kindLabel: String { kind?.rawValue ?? "—" }
}

enum LocalProcessSignal: String, Codable, Sendable {
    case quit, forceQuit

    func send(to id: LocalProcess.ID) throws {
        try LocalProcessInventory.checkIdentity(id)
        guard Darwin.kill(id.pid, self == .quit ? SIGTERM : SIGKILL) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

final class LocalProcessInventory {
    private struct GPUClient {
        let pid: pid_t
        let nanoseconds: UInt64
    }

    private var previousTime: UInt64?
    private var previousCPU: [LocalProcess.ID: UInt64] = [:]
    private var previousGPU: [UInt64: GPUClient]?
    private var previousProcessIDs: [pid_t: LocalProcess.ID] = [:]
    private var users: [uid_t: String] = [:]

    func read() throws -> [LocalProcess] {
        let processes = try Self.processes()
        let gpuClients = Self.gpuClients()
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = previousTime.map { now - $0 }
        var cpuTimes: [LocalProcess.ID: UInt64] = [:]
        var processIDs: [pid_t: LocalProcess.ID] = [:]
        var gpuDeltas: [pid_t: Double] = [:]
        for (id, client) in gpuClients ?? [:] {
            if let previous = previousGPU?[id], previous.pid == client.pid,
               client.nanoseconds >= previous.nanoseconds {
                gpuDeltas[client.pid, default: 0] += Double(client.nanoseconds - previous.nanoseconds)
            }
        }

        let rows = processes.map { entry in
            let process = entry.kp_proc
            let id = LocalProcess.ID(process)
            processIDs[id.pid] = id

            var usage = rusage_info_v2()
            let hasUsage = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(id.pid, RUSAGE_INFO_V2, $0) == 0
                }
            }
            var task = proc_taskinfo()
            let hasTask = Self.readInfo(id.pid, PROC_PIDTASKINFO, into: &task)
            var cpu: Double?
            if hasUsage {
                let time = usage.ri_user_time + usage.ri_system_time
                cpuTimes[id] = time
                if let elapsed, elapsed > 0, let previous = previousCPU[id], time >= previous {
                    cpu = Double(time - previous) * Self.nanosecondsPerTick / Double(elapsed)
                }
            }

            var gpu: Double?
            if let elapsed, elapsed > 0, gpuClients != nil, previousGPU != nil,
               previousProcessIDs[id.pid] == id {
                gpu = (gpuDeltas[id.pid] ?? 0) / Double(elapsed)
            }
            return LocalProcess(id: id, name: Self.name(process), user: user(entry.kp_eproc.e_ucred.cr_uid),
                                kind: Self.kind(process), memory: hasUsage ? usage.ri_phys_footprint : nil,
                                threads: hasTask ? task.pti_threadnum : nil, cpu: cpu, gpu: gpu)
        }
        previousTime = now
        previousCPU = cpuTimes
        previousGPU = gpuClients
        previousProcessIDs = processIDs
        return rows
    }

    private static func processes() throws -> [kinfo_proc] {
        var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let stride = MemoryLayout<kinfo_proc>.stride
        // Processes can start between measuring and filling the buffer.
        for _ in 0..<4 {
            var bytes = 0
            guard sysctl(&query, u_int(query.count), nil, &bytes, nil, 0) == 0 else { break }
            var entries = [kinfo_proc](repeating: kinfo_proc(), count: bytes / stride + 64)
            let status = entries.withUnsafeMutableBytes { buffer in
                bytes = buffer.count
                return sysctl(&query, u_int(query.count), buffer.baseAddress, &bytes, nil, 0)
            }
            if status == 0 { return Array(entries.prefix(bytes / stride)) }
            if errno != ENOMEM { break }
        }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    static func checkIdentity(_ id: LocalProcess.ID) throws {
        guard id.pid > 1 else { throw POSIXError(.EPERM) }
        var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, id.pid]
        var entry = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&query, u_int(query.count), &entry, &size, nil, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard size != 0, LocalProcess.ID(entry.kp_proc) == id else {
            throw POSIXError(.ESRCH)
        }
    }

    private static func readInfo<T>(_ pid: pid_t, _ flavor: Int32, into value: inout T) -> Bool {
        let size = Int32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) {
            proc_pidinfo(pid, flavor, 0, $0.baseAddress, size) == size
        }
    }

    private static func name(_ process: extern_proc) -> String {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(process.p_pid, &path, UInt32(path.count)) > 0,
           let path = String(validatingUTF8: path), let name = path.split(separator: "/").last {
            return String(name)
        }
        return withUnsafeBytes(of: process.p_comm) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static let hostKind: LocalProcess.Kind = {
        var arm64: Int32 = 0
        var size = MemoryLayout<Int32>.size
        sysctlbyname("hw.optional.arm64", &arm64, &size, nil, 0)
        return arm64 == 1 ? .apple : .intel
    }()

    private static let nanosecondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom)
    }()

    private static func kind(_ process: extern_proc) -> LocalProcess.Kind? {
        if process.p_flag & P_TRANSLATED != 0 { return .intel }
        var architecture = proc_archinfo()
        if readInfo(process.p_pid, PROC_PIDARCHINFO, into: &architecture) {
            switch architecture.p_cputype {
            case CPU_TYPE_ARM, CPU_TYPE_ARM64: return .apple
            case CPU_TYPE_X86, CPU_TYPE_X86_64: return .intel
            default: break
            }
        }
        return hostKind
    }

    private func user(_ uid: uid_t) -> String {
        if let name = users[uid] { return name }
        var buffer = [CChar](repeating: 0, count: max(4096, sysconf(_SC_GETPW_R_SIZE_MAX)))
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let name = buffer.withUnsafeMutableBufferPointer { buffer -> String? in
            guard getpwuid_r(uid, &entry, buffer.baseAddress, buffer.count, &result) == 0,
                  result != nil, let name = entry.pw_name else { return nil }
            return String(validatingUTF8: name)
        } ?? String(uid)
        users[uid] = name
        return name
    }

    private static func gpuClients() -> [UInt64: GPUClient]? {
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"),
                                           &accelerators) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(accelerators) }
        var clients: [UInt64: GPUClient] = [:]
        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var children: io_iterator_t = 0
            // GPU clients are children in the registry and may not be registered for matching.
            guard IORegistryEntryCreateIterator(accelerator, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                                &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let entry = IOIteratorNext(children), entry != 0 {
                defer { IOObjectRelease(entry) }
                if let (id, client) = gpuClient(entry) { clients[id] = client }
            }
        }
        // Some driver versions don't publish per-client counters.
        return clients.isEmpty ? nil : clients
    }

    private static func gpuClient(_ entry: io_registry_entry_t) -> (UInt64, GPUClient)? {
        var id: UInt64 = 0
        guard let creator = property("IOUserClientCreator", of: entry) as? String,
              creator.hasPrefix("pid "), let pid = pid_t(creator.dropFirst(4).prefix { $0.isNumber }),
              IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS else { return nil }
        // A process can own multiple clients. Keep each counter separate when clients close.
        let usage = property("AppUsage", of: entry) as? [[String: Any]]
        let times = usage?.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value } ?? []
        if !times.isEmpty { return (id, GPUClient(pid: pid, nanoseconds: times.reduce(0, +))) }
        guard let time = property("accumulatedGPUTime", of: entry) as? NSNumber else { return nil }
        return (id, GPUClient(pid: pid, nanoseconds: time.uint64Value))
    }

    private static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
