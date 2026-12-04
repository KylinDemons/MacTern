import Foundation

struct LinuxGPU: Identifiable {
    enum Vendor: String {
        case nvidia = "NVIDIA"
        case amd = "AMD"
        case intel = "Intel"
        case mali = "ARM Mali"

        init?(recordType: Substring) {
            switch recordType {
            case "gpu", "nvidia": self = .nvidia
            case "amd": self = .amd
            case "intel": self = .intel
            case "mali": self = .mali
            default: return nil
            }
        }
    }

    let id: String
    let index: Int
    let vendor: Vendor
    let name: String
    let utilization: Double?
    let memoryUsed: UInt64?
    let memoryTotal: UInt64?
    let temperature: Double?
    let powerDraw: Double?
    let powerLimit: Double?

    var label: String { "#\(index) · \(name)" }

    init?(record: Substring, vendor: Vendor, hasSensors: Bool) {
        let last = hasSensors ? 8 : 5
        let fields = record.split(separator: ",", maxSplits: last, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count == last + 1, !fields[0].isEmpty, let index = Int(fields[1]), index >= 0 else { return nil }
        self.id = fields[0]
        self.index = index
        self.vendor = vendor
        name = fields[last]
        utilization = Double(fields[2]).flatMap { (0...100).contains($0) ? $0 : nil }
        func bytes(_ text: String) -> UInt64? {
            guard let count = UInt64(text) else { return nil }
            let (value, overflow) = count.multipliedReportingOverflow(by: vendor == .nvidia ? 1_048_576 : 1)
            return overflow ? nil : value
        }
        memoryUsed = bytes(fields[3])
        memoryTotal = bytes(fields[4])
        func sensor(_ index: Int, divisor: Double) -> Double? {
            guard hasSensors, let value = Double(fields[index]), value.isFinite, value >= 0 else { return nil }
            return vendor == .nvidia ? value : value / divisor
        }
        temperature = sensor(5, divisor: 1000)
        powerDraw = sensor(6, divisor: 1_000_000)
        powerLimit = sensor(7, divisor: 1_000_000)
    }
}

struct LinuxGPUSummary {
    let devices: [LinuxGPU]

    var busiest: LinuxGPU? {
        devices.filter { $0.utilization != nil }.max { left, right in
            if left.utilization == right.utilization { return left.index > right.index }
            return (left.utilization ?? 0) < (right.utilization ?? 0)
        }
    }

    var average: Double? {
        let values = devices.compactMap(\.utilization)
        guard !values.isEmpty, values.count == devices.count else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    func total(_ field: KeyPath<LinuxGPU, UInt64?>) -> UInt64? {
        let devicesWithVRAM = devices.filter { $0.memoryUsed != nil || $0.memoryTotal != nil }
        guard !devicesWithVRAM.isEmpty else { return nil }
        var sum: UInt64 = 0
        for device in devicesWithVRAM {
            guard let value = device[keyPath: field] else { return nil }
            let (next, overflow) = sum.addingReportingOverflow(value)
            guard !overflow else { return nil }
            sum = next
        }
        return sum
    }

    var models: String {
        let counts = Dictionary(grouping: devices, by: \.name)
        return counts.keys.sorted().map { name in
            let count = counts[name]?.count ?? 0
            return count > 1 ? "\(name) × \(count)" : name
        }.joined(separator: " · ")
    }
}

struct LinuxGPUProcess {
    let pid: Int
    let user: String?
    let name: String
    let memory: UInt64?

    static func read(deviceID: String, host: HostProfile, ssh: OpenSSH) async throws -> [Self] {
        let command = "LC_ALL=C timeout -k 1 3 nvidia-smi -q -x -i " + RemoteFileShell.quote(deviceID)
        let processes = try decode(await ssh.run(command, on: host), deviceID: deviceID)
        guard !processes.isEmpty else { return processes }

        let pids = Set(processes.map(\.pid)).sorted().map(String.init).joined(separator: ",")
        let userQuery = "LC_ALL=C timeout -k 1 3 ps -q \(pids) -o pid= -o euser:128="
        guard let output = try? await ssh.run(userQuery, on: host) else {
            try Task.checkCancellation()
            return processes
        }
        var users: [Int: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if fields.count == 2, let pid = Int(fields[0]) {
                users[pid] = fields[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return processes.map { Self(pid: $0.pid, user: users[$0.pid], name: $0.name, memory: $0.memory) }
    }

    static func decode(_ xml: String, deviceID: String) throws -> [Self] {
        let unavailable = MacTernError(message: String(localized: "GPU process data unavailable."))
        let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        let gpu = document.rootElement()?.elements(forName: "gpu").first {
            $0.elements(forName: "uuid").first?.stringValue == deviceID
        }
        guard let processes = gpu?.elements(forName: "processes").first else { throw unavailable }
        let records = processes.elements(forName: "process_info")
        if records.isEmpty {
            let status = processes.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard status.isEmpty || status == "None" else { throw unavailable }
        }
        return try records.map { node in
            func field(_ name: String) -> String? { node.elements(forName: name).first?.stringValue }
            guard let pid = field("pid").flatMap(Int.init), pid > 0 else { throw unavailable }
            let parts = field("used_memory")?.split(whereSeparator: \.isWhitespace) ?? []
            var memory: UInt64?
            if parts.count == 2, parts[1] == "MiB", let mib = UInt64(parts[0]) {
                let (bytes, overflow) = mib.multipliedReportingOverflow(by: 1_048_576)
                if !overflow { memory = bytes }
            }
            return Self(pid: pid, user: nil, name: field("process_name") ?? "—", memory: memory)
        }.sorted {
            if $0.memory == $1.memory { return $0.pid < $1.pid }
            return ($0.memory ?? 0) > ($1.memory ?? 0)
        }
    }
}
