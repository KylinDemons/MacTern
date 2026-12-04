import Darwin
import Foundation
import IOKit
import Observation

struct TrafficCounterPair: Codable {
    let input: UInt64
    let output: UInt64

    static func difference<Key>(_ current: [Key: Self], from previous: [Key: Self]) -> Self? {
        var input: UInt64 = 0
        var output: UInt64 = 0
        var matched = false
        for (key, new) in current {
            guard let old = previous[key], new.input >= old.input, new.output >= old.output else { continue }
            let (nextInput, inputOverflow) = input.addingReportingOverflow(new.input - old.input)
            let (nextOutput, outputOverflow) = output.addingReportingOverflow(new.output - old.output)
            guard !inputOverflow, !outputOverflow else { return nil }
            input = nextInput
            output = nextOutput
            matched = true
        }
        return matched ? Self(input: input, output: output) : nil
    }
}

struct MacTrafficCounters {
    var disk: [UInt64: TrafficCounterPair] = [:]
    var network: [String: TrafficCounterPair] = [:]

    static func read() -> Self {
        Self(disk: readDisk(), network: readNetwork())
    }

    private static func readDisk() -> [UInt64: TrafficCounterPair] {
        var counters: [UInt64: TrafficCounterPair] = [:]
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
                counters[id] = TrafficCounterPair(input: read.uint64Value, output: written.uint64Value)
            }
        }
        return counters
    }

    static func readNetwork() -> [String: TrafficCounterPair] {
        var counters: [String: TrafficCounterPair] = [:]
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
            counters[name] = TrafficCounterPair(input: UInt64(data.ifi_ibytes), output: UInt64(data.ifi_obytes))
        }
        if let wide = network64(names: Set(counters.keys)) { return wide }
        return Dictionary(uniqueKeysWithValues: counters.map { ("\($0.key):32", $0.value) })
    }

    private static func network64(names: Set<String>) -> [String: TrafficCounterPair]? {
        var mib = [CTL_NET, PF_ROUTE, 0, AF_UNSPEC, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size + 4096)
        size = bytes.count
        let status = bytes.withUnsafeMutableBytes { sysctl(&mib, u_int(mib.count), $0.baseAddress, &size, nil, 0) }
        guard status == 0 else { return nil }
        return bytes.withUnsafeBytes { buffer in
            var offset = 0
            var counters: [String: TrafficCounterPair] = [:]
            while offset + 4 <= size {
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4, offset + length <= size else { break }
                if buffer[offset + 3] == RTM_IFINFO2, length >= MemoryLayout<if_msghdr2>.size {
                    let message = buffer.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
                    if if_indextoname(UInt32(message.ifm_index), &nameBuffer) != nil {
                        let name = String(cString: nameBuffer)
                        if names.contains(name) {
                            counters[name] = TrafficCounterPair(input: message.ifm_data.ifi_ibytes, output: message.ifm_data.ifi_obytes)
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
        var networkBytes: UInt64?
    }

    private static let storageKey = "localMonitorTrafficByDay"
    private var days: [String: Day]

    init() {
        let data = UserDefaults.standard.data(forKey: Self.storageKey)
        days = data.flatMap { try? JSONDecoder().decode([String: Day].self, from: $0) } ?? [:]
    }

    func totals(at date: Date) -> (networkToday: UInt64?, networkWeek: UInt64?) {
        let today = days[Self.dayKey(date)]
        let calendar = Calendar.autoupdatingCurrent
        let recent = (0..<7).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: date)
                .flatMap { days[Self.dayKey($0)]?.networkBytes }
        }
        return (today?.networkBytes, recent.isEmpty ? nil : recent.reduce(0, +))
    }

    func poll() async {
        var previous: (date: Date, monotonic: TimeInterval, counters: [String: TrafficCounterPair])?
        while !Task.isCancelled {
            let counters = await Task.detached(priority: .utility) { MacTrafficCounters.readNetwork() }.value
            guard !Task.isCancelled else { return }
            let date = Date()
            let monotonic = ProcessInfo.processInfo.systemUptime
            if let previous, (0...90).contains(monotonic - previous.monotonic),
               (0...90).contains(date.timeIntervalSince(previous.date)),
               let network = TrafficCounterPair.difference(counters, from: previous.counters) {
                record(network: network.input + network.output, from: previous.date, to: date)
            }
            let delay: Duration = previous == nil ? .milliseconds(300) : .seconds(15)
            previous = (date, monotonic, counters)
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
        }
    }

    private func record(network: UInt64, from start: Date, to end: Date) {
        let calendar = Calendar.autoupdatingCurrent
        let startOfDay = calendar.startOfDay(for: end)
        if start < startOfDay, end > start, end.timeIntervalSince(start) <= 120 {
            let fraction = startOfDay.timeIntervalSince(start) / end.timeIntervalSince(start)
            let earlierNetwork = UInt64(Double(network) * fraction)
            add(network: earlierNetwork, to: start)
            add(network: network - earlierNetwork, to: end)
        } else {
            add(network: network, to: end)
        }
        let keys = Set((0..<7).compactMap { calendar.date(byAdding: .day, value: -$0, to: end).map(Self.dayKey) })
        days = days.filter { keys.contains($0.key) }
        if let data = try? JSONEncoder().encode(days) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }

    private func add(network: UInt64, to date: Date) {
        let key = Self.dayKey(date)
        var day = days[key] ?? Day()
        day.networkBytes = (day.networkBytes ?? 0) + network
        days[key] = day
    }

    private static func dayKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let date = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(date.year ?? 0)-\(date.month ?? 0)-\(date.day ?? 0)"
    }
}
