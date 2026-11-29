import Darwin
import Foundation
import IOKit
import Observation

struct MacTrafficCounters {
    struct Pair: Codable {
        let input: UInt64
        let output: UInt64

        static func difference<Key>(_ current: [Key: Pair], from previous: [Key: Pair]) -> Pair? {
            var input: UInt64 = 0
            var output: UInt64 = 0
            var matched = false
            for (key, new) in current {
                guard let old = previous[key], new.input >= old.input, new.output >= old.output else { continue }
                input += new.input - old.input
                output += new.output - old.output
                matched = true
            }
            return matched ? Pair(input: input, output: output) : nil
        }
    }

    var disk: [UInt64: Pair] = [:]
    var network: [String: Pair] = [:]

    static func read() -> Self {
        var counters = Self()
        for driver in ioServices("IOBlockStorageDriver") {
            var device: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(driver, kIOServicePlane, &device) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(device) }
            guard let location = ioProperty(device, "Protocol Characteristics") as? [String: String],
                  location["Physical Interconnect Location"] == "Internal",
                  location["Physical Interconnect"] != "Secure Digital",
                  let stats = ioProperty(driver, "Statistics") as? [String: NSNumber],
                  let read = stats["Bytes (Read)"], let written = stats["Bytes (Write)"] else { continue }
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(driver, &id) == KERN_SUCCESS {
                counters.disk[id] = Pair(input: read.uint64Value, output: written.uint64Value)
            }
        }

        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return counters }
        defer { freeifaddrs(head) }
        var next: UnsafeMutablePointer<ifaddrs>? = head
        while let pointer = next {
            let interface = pointer.pointee
            next = interface.ifa_next
            guard interface.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  let raw = interface.ifa_data, let namePointer = interface.ifa_name else { continue }
            let name = String(cString: namePointer)
            let data = raw.assumingMemoryBound(to: if_data.self).pointee
            guard (name.hasPrefix("en") && Int(name.dropFirst(2)) != nil && data.ifi_type == IFT_ETHER)
                || name.hasPrefix("pdp_ip") else { continue }
            // getifaddrs exposes 32-bit byte counts. NET_RT_IFLIST2 supplies the 64-bit counters.
            counters.network[name] = Pair(input: UInt64(data.ifi_ibytes), output: UInt64(data.ifi_obytes))
        }
        if let wide = network64(names: Set(counters.network.keys)) {
            counters.network = wide
        } else {
            counters.network = Dictionary(uniqueKeysWithValues: counters.network.map { ("\($0.key):32", $0.value) })
        }
        return counters
    }

    private static func network64(names: Set<String>) -> [String: Pair]? {
        var mib = [CTL_NET, PF_ROUTE, 0, AF_UNSPEC, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size + 4096)
        size = bytes.count
        let status = bytes.withUnsafeMutableBytes { sysctl(&mib, u_int(mib.count), $0.baseAddress, &size, nil, 0) }
        guard status == 0 else { return nil }
        return bytes.withUnsafeBytes { buffer in
            var offset = 0
            var counters: [String: Pair] = [:]
            while offset + 4 <= size {
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4, offset + length <= size else { break }
                if buffer[offset + 3] == RTM_IFINFO2, length >= MemoryLayout<if_msghdr2>.size {
                    let message = buffer.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
                    if if_indextoname(UInt32(message.ifm_index), &nameBuffer) != nil {
                        let name = String(cString: nameBuffer)
                        if names.contains(name) {
                            counters[name] = Pair(input: message.ifm_data.ifi_ibytes, output: message.ifm_data.ifi_obytes)
                        }
                    }
                }
                offset += length
            }
            return counters
        }
    }
}

@MainActor @Observable
final class MacTrafficHistory {
    private struct Day: Codable {
        var diskWritten: UInt64?
        var networkBytes: UInt64?
    }

    private static let storageKey = "localMonitorTrafficByDay"
    private var days: [String: Day]

    init() {
        let data = UserDefaults.standard.data(forKey: Self.storageKey)
        days = data.flatMap { try? JSONDecoder().decode([String: Day].self, from: $0) } ?? [:]
    }

    func totals(at date: Date) -> (diskToday: UInt64?, networkToday: UInt64?, networkWeek: UInt64?) {
        let today = days[Self.dayKey(date)]
        let calendar = Calendar.autoupdatingCurrent
        let recent = (0..<7).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: date)
                .flatMap { days[Self.dayKey($0)]?.networkBytes }
        }
        return (today?.diskWritten, today?.networkBytes, recent.isEmpty ? nil : recent.reduce(0, +))
    }

    func poll() async {
        var previous: (date: Date, monotonic: TimeInterval, counters: MacTrafficCounters)?
        while !Task.isCancelled {
            let counters = await Task.detached(priority: .utility) { MacTrafficCounters.read() }.value
            guard !Task.isCancelled else { return }
            let date = Date()
            let monotonic = ProcessInfo.processInfo.systemUptime
            if let previous, (0...90).contains(monotonic - previous.monotonic),
               (0...90).contains(date.timeIntervalSince(previous.date)) {
                let disk = MacTrafficCounters.Pair.difference(counters.disk, from: previous.counters.disk)?.output
                let network = MacTrafficCounters.Pair.difference(counters.network, from: previous.counters.network)
                    .map { $0.input + $0.output }
                if disk != nil || network != nil { record(disk: disk, network: network, from: previous.date, to: date) }
            }
            previous = (date, monotonic, counters)
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
        }
    }

    private func record(disk: UInt64?, network: UInt64?, from start: Date, to end: Date) {
        let calendar = Calendar.autoupdatingCurrent
        let startOfDay = calendar.startOfDay(for: end)
        if start < startOfDay, end > start, end.timeIntervalSince(start) <= 120 {
            let fraction = startOfDay.timeIntervalSince(start) / end.timeIntervalSince(start)
            let earlierDisk = disk.map { UInt64(Double($0) * fraction) }
            let earlierNetwork = network.map { UInt64(Double($0) * fraction) }
            add(disk: earlierDisk, network: earlierNetwork, to: start)
            add(disk: disk.map { $0 - (earlierDisk ?? 0) }, network: network.map { $0 - (earlierNetwork ?? 0) }, to: end)
        } else {
            add(disk: disk, network: network, to: end)
        }
        let keys = Set((0..<7).compactMap { calendar.date(byAdding: .day, value: -$0, to: end).map(Self.dayKey) })
        days = days.filter { keys.contains($0.key) }
        if let data = try? JSONEncoder().encode(days) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }

    private func add(disk: UInt64?, network: UInt64?, to date: Date) {
        let key = Self.dayKey(date)
        var day = days[key] ?? Day()
        if let disk { day.diskWritten = (day.diskWritten ?? 0) + disk }
        if let network { day.networkBytes = (day.networkBytes ?? 0) + network }
        days[key] = day
    }

    private static func dayKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let date = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(date.year ?? 0)-\(date.month ?? 0)-\(date.day ?? 0)"
    }
}
