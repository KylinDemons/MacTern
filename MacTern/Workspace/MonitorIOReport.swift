import Foundation

struct NeuralSample {
    struct Activity {
        enum Source {
            case cluster, compute, voltage, interconnect

            var isEstimate: Bool { self == .voltage || self == .interconnect }
        }

        let percentage: Double
        let source: Source
    }

    var activity: Activity?
    var memoryPerSecond: Double?
    var estimatedBandwidth = false
}

// IOReport is optional and its channel names vary by chip and macOS release.
final class MonitorIOReport {
    private typealias CopyChannels = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFDictionary, UnsafeMutablePointer<Unmanaged<CFDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<CFTypeRef>?
    private typealias Sample = @convention(c) (CFTypeRef, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Iterate = @convention(c) (CFDictionary, @convention(block) (CFDictionary) -> Int32) -> Int32
    private typealias ChannelString = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    private typealias StateCount = @convention(c) (CFDictionary) -> Int32
    private typealias ChannelValue = @convention(c) (CFDictionary, Int32) -> Int64

    private struct Subscription {
        let handle: CFTypeRef
        let channels: CFDictionary
        var previous: CFDictionary?
    }

    private let library: UnsafeMutableRawPointer
    private let sample: Sample
    private let delta: Delta
    private let iterate: Iterate
    private let channelName: ChannelString
    private let unitLabel: ChannelString
    private let stateName: StateName
    private let stateCount: StateCount
    private let residency: ChannelValue
    private let integer: ChannelValue
    private var activity: Subscription?
    private var compute: [Subscription] = []
    private var voltage: [Subscription] = []
    private var interconnect: Subscription?
    private var byteCounters: Subscription?
    private var bandwidthBands: [Subscription] = []
    private var previousTime: TimeInterval?

    init?() {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        func resolve<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        guard let copy = resolve("IOReportCopyChannelsInGroup", CopyChannels.self),
              let subscribe = resolve("IOReportCreateSubscription", Subscribe.self),
              let sample = resolve("IOReportCreateSamples", Sample.self),
              let delta = resolve("IOReportCreateSamplesDelta", Delta.self),
              let iterate = resolve("IOReportIterate", Iterate.self),
              let channelName = resolve("IOReportChannelGetChannelName", ChannelString.self),
              let unitLabel = resolve("IOReportChannelGetUnitLabel", ChannelString.self),
              let stateName = resolve("IOReportStateGetNameForIndex", StateName.self),
              let stateCount = resolve("IOReportStateGetCount", StateCount.self),
              let residency = resolve("IOReportStateGetResidency", ChannelValue.self),
              let integer = resolve("IOReportSimpleGetIntegerValue", ChannelValue.self) else {
            dlclose(library)
            return nil
        }
        func subscription(_ group: String, _ subgroup: String, matching predicate: (String) -> Bool) -> Subscription? {
            guard let groupChannels = copy(group as CFString, subgroup as CFString, 0, 0, 0)?.takeRetainedValue(),
                  let channels = (groupChannels as NSDictionary)["IOReportChannels"] as? [NSDictionary] else { return nil }
            let selected = channels.filter { channel in
                channelName(channel as CFDictionary).map { predicate($0.takeUnretainedValue() as String) } ?? false
            }
            guard !selected.isEmpty else { return nil }
            let desired = (groupChannels as NSDictionary).mutableCopy() as! NSMutableDictionary
            desired["IOReportChannels"] = NSMutableArray(array: selected)
            var result: Unmanaged<CFDictionary>?
            guard let handle = subscribe(nil, desired as CFDictionary, &result, 0, nil)?.takeRetainedValue(),
                  let subscribed = result?.takeRetainedValue() else { return nil }
            return Subscription(handle: handle, channels: subscribed)
        }
        self.library = library
        self.sample = sample
        self.delta = delta
        self.iterate = iterate
        self.channelName = channelName
        self.unitLabel = unitLabel
        self.stateName = stateName
        self.stateCount = stateCount
        self.residency = residency
        self.integer = integer
        activity = subscription("SoC Stats", "Cluster Power States") { $0.uppercased().contains("ANE") }
        byteCounters = subscription("AMC Stats", "Perf Counters") {
            Self.neuralChannel($0) && $0.uppercased().contains(" DCS ")
        }
        let cluster: (String) -> Bool = { name in
            let name = name.uppercased()
            return name == "ANE" || (name.hasPrefix("ANE") && Int(name.dropFirst(3)) != nil)
        }
        if let pmp = subscription("PMP", "SOC Floor", matching: cluster) {
            voltage = [pmp]
        } else {
            voltage = (0..<4).compactMap { subscription("PMP\($0)", "SOC Floor", matching: cluster) }
        }
        interconnect = subscription("PMP", "SOC Floor") { $0.uppercased() == "ANE-AF-BW" }
        if let pmp = subscription("PMP", "Fast-Die CE", matching: cluster) {
            compute = [pmp]
        } else {
            compute = (0..<4).compactMap { subscription("PMP\($0)", "Fast-Die CE", matching: cluster) }
        }
        let combined: (String) -> Bool = { Self.neuralChannel($0) && $0.uppercased().hasSuffix(" RD+WR") }
        if let pmp = subscription("PMP", "DCS BW", matching: combined) {
            bandwidthBands = [pmp]
        } else {
            bandwidthBands = (0..<4).compactMap { subscription("PMP\($0)", "DCS BW", matching: combined) }
        }
    }

    deinit {
        activity = nil
        compute.removeAll()
        voltage.removeAll()
        interconnect = nil
        byteCounters = nil
        bandwidthBands.removeAll()
        dlclose(library)
    }

    func read(at time: TimeInterval) -> NeuralSample {
        let elapsed = previousTime.map { time - $0 } ?? 0
        previousTime = time
        let activeDelta = nextDelta(&activity)
        let computeDelta = compute.indices.compactMap { index in nextDelta(&compute[index]) }
        let voltageDelta = voltage.indices.compactMap { index in nextDelta(&voltage[index]) }
        let interconnectDelta = nextDelta(&interconnect)
        let bytesDelta = nextDelta(&byteCounters)
        let bands = bandwidthBands.indices.compactMap { index in nextDelta(&bandwidthBands[index]) }
        guard elapsed > 0, elapsed < 20 else { return NeuralSample() }

        var result = NeuralSample()
        result.activity = peakActivity(in: activeDelta.map { [$0] } ?? [], source: .cluster) { states in
            guard let active = states["ACT"] ?? states["ACTIVE"],
                  states["INACT"] != nil || states["INACTIVE"] != nil || states["IDLE"] != nil else { return nil }
            let total = states.values.reduce(0, +)
            return total > 0 ? 100 * active / total : nil
        } ?? peakActivity(in: computeDelta, source: .compute) { Self.weightedMean($0, unit: "%") }
          ?? peakActivity(in: voltageDelta, source: .voltage) { Self.aboveVoltageFloor($0) }
          ?? peakActivity(in: interconnectDelta.map { [$0] } ?? [], source: .interconnect) { states in
              // On the M5 this counter advances at 24 MHz, including at the minimum floor.
              // Check that it covers the sample window before treating idle time as a measured zero.
              let measuredTicks = states.values.reduce(0, +)
              let expectedTicks = elapsed * 24_000_000
              guard (0.75...1.25).contains(measuredTicks / expectedTicks) else { return nil }
              return Self.aboveVoltageFloor(states)
          }

        if let bytesDelta {
            var readWrite: [Double] = []
            var combined: [Double] = []
            _ = iterate(bytesDelta) { channel in
                let name = self.channelName(channel)?.takeUnretainedValue() as String? ?? ""
                let unit = self.unitLabel(channel)?.takeUnretainedValue() as String? ?? ""
                guard ["bytes", "byte", "b"].contains(unit.lowercased()) else { return 0 }
                let value = self.integer(channel, 0)
                guard value >= 0 else { return 0 }
                let direction = name.uppercased()
                if direction.hasSuffix(" RD+WR") {
                    combined.append(Double(value))
                } else if direction.hasSuffix(" RD") || direction.hasSuffix(" WR") {
                    readWrite.append(Double(value))
                }
                return 0
            }
            let values = combined.isEmpty ? readWrite : combined
            if !values.isEmpty { result.memoryPerSecond = values.reduce(0, +) / elapsed }
        }
        if result.memoryPerSecond == nil {
            var estimates: [Double] = []
            for band in bands {
                _ = iterate(band) { channel in
                    if let rate = Self.weightedMean(self.states(in: channel), unit: "GB/S") {
                        estimates.append(1e9 * rate)
                    }
                    return 0
                }
            }
            if !estimates.isEmpty {
                result.memoryPerSecond = estimates.reduce(0, +)
                result.estimatedBandwidth = true
            }
        }
        return result
    }

    private static func neuralChannel(_ name: String) -> Bool {
        name.uppercased().split(separator: " ").contains { $0.hasPrefix("ANE") || $0.hasPrefix("NEURAL") }
    }

    private func peakActivity(in samples: [CFDictionary], source: NeuralSample.Activity.Source,
                              percentage: ([String: Double]) -> Double?) -> NeuralSample.Activity? {
        var highest: Double?
        for sample in samples {
            _ = iterate(sample) { channel in
                if let value = percentage(states(in: channel, requireComplete: source == .interconnect)),
                   (0...100).contains(value) {
                    highest = max(highest ?? 0, value)
                }
                return 0
            }
        }
        return highest.map { NeuralSample.Activity(percentage: $0, source: source) }
    }

    private static func aboveVoltageFloor(_ states: [String: Double]) -> Double? {
        guard let minimum = states["VMIN"] else { return nil }
        let total = states.values.reduce(0, +)
        return total > 0 ? 100 * (total - minimum) / total : nil
    }

    private static func weightedMean(_ states: [String: Double], unit: String) -> Double? {
        var time = 0.0
        var weighted = 0.0
        for (label, duration) in states {
            guard label.hasSuffix(unit),
                  let value = Double(label.dropLast(unit.count).trimmingCharacters(in: .whitespaces)),
                  value.isFinite, value >= 0 else { continue }
            time += duration
            weighted += value * duration
        }
        return time > 0 ? weighted / time : nil
    }

    private func nextDelta(_ subscription: inout Subscription?) -> CFDictionary? {
        guard let handle = subscription?.handle, let channels = subscription?.channels,
              let current = sample(handle, channels, nil)?.takeRetainedValue() else {
            subscription?.previous = nil
            return nil
        }
        let previous = subscription?.previous
        subscription?.previous = current
        return previous.flatMap { delta($0, current, nil)?.takeRetainedValue() }
    }

    private func nextDelta(_ subscription: inout Subscription) -> CFDictionary? {
        var optional: Subscription? = subscription
        let result = nextDelta(&optional)
        subscription.previous = optional?.previous
        return result
    }

    private func states(in channel: CFDictionary, requireComplete: Bool = false) -> [String: Double] {
        let count = stateCount(channel)
        guard (1...256).contains(count) else { return [:] }
        var states: [String: Double] = [:]
        for index in 0..<count {
            let duration = residency(channel, index)
            guard let name = stateName(channel, index)?.takeUnretainedValue() as String?, duration >= 0 else {
                if requireComplete { return [:] }
                continue
            }
            states[name.trimmingCharacters(in: .whitespaces).uppercased(), default: 0] += Double(duration)
        }
        return states
    }
}
