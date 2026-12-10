import Darwin
import Foundation
import Metal
import Virtualization

struct HostDetails: Codable {
    let name: String?
    let system: String?
    let architecture: String?
    let processor: String?
    let logicalCores: Int?
    var remoteKernel: String? = nil
    var linux: LinuxHostDetails? = nil
    var platformOverview: SSHPlatformOverview? = nil
    var uptime: TimeInterval? = nil
    var swapUsed: UInt64? = nil

    var remotePlatform: SSHPlatform {
        switch remoteKernel {
        case "Linux": .linux
        case "Darwin": .macOS
        case "Windows": .windows
        default: .unknown
        }
    }

    // Uptime and swap usage describe one probe and are excluded from the snapshot.
    private enum CodingKeys: String, CodingKey {
        case name, system, architecture, processor, logicalCores, remoteKernel, linux, platformOverview
    }

    fileprivate static func readLocal() -> Self {
        let process = ProcessInfo.processInfo
        let version = process.operatingSystemVersion
        let release = "\(version.majorVersion).\(version.minorVersion)"
        let system = "macOS " + (version.patchVersion == 0 ? release : "\(release).\(version.patchVersion)")
        return Self(
            name: process.hostName,
            system: systemString("kern.osversion").map { build in
                String(localized: "\(system) (\(build))")
            } ?? system,
            architecture: systemString("hw.machine"),
            processor: systemString("machdep.cpu.brand_string"),
            logicalCores: process.activeProcessorCount,
            uptime: process.systemUptime
        )
    }

    static let remoteCommand = "sh -c '" + remoteScript.replacingOccurrences(of: "'", with: "'\\''") + "'"

    private static let remoteScript = #"""
    export LC_ALL=C
    kernel=$(uname -s) || exit 1
    release_version=$(uname -r)
    architecture=$(uname -m)
    printf 'kernel=%s\nname=%s\narchitecture=%s\n' "$kernel" "$(uname -n)" "$architecture"
    printf 'system=%s %s\n' "$kernel" "$release_version"
    if [ "$kernel" = Linux ]; then
        for release in /etc/os-release /usr/lib/os-release; do
            if [ -r "$release" ]; then
                sed -n 's/^PRETTY_NAME=/distribution=/p' "$release" | head -n 1
                break
            fi
        done
        if [ -r /proc/cpuinfo ]; then
            awk -F: '/^(model name|cpu model)[[:space:]]*:/ {
                sub(/^[[:space:]]+/, "", $2); if (length($2)) { print "processor=" $2; exit }
            }' /proc/cpuinfo
        fi
        if [ -r /proc/uptime ]; then
            awk 'NR == 1 { print "uptime=" $1 }' /proc/uptime
        fi
        \#(LinuxHostDetails.remoteProbe)
    elif [ "$kernel" = Darwin ]; then
        \#(SSHPlatformOverview.macProbe)
    fi
    cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || cores=$(grep -c '^cpu[0-9]' /proc/stat 2>/dev/null)
    printf 'cores=%s\n' "$cores"
    """#

    static func decode(_ output: String) throws -> Self {
        var records: [String: [String]] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            records[String(pair[0]), default: []].append(String(pair[1]))
        }
        let fields = records.compactMapValues { values in
            values.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?
                .trimmingCharacters(in: .whitespaces)
        }
        guard let kernel = fields["kernel"] else {
            throw MacTernError(message: String(localized: "The host did not return system information."))
        }

        func unquote(_ value: String) -> String {
            guard value.count >= 2, let quote = value.first,
                  quote == "\"" || quote == "'", value.last == quote else { return value }
            return String(value.dropFirst().dropLast())
        }

        let cores = fields["cores"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        return Self(
            name: fields["name"],
            system: fields["distribution"].map(unquote).flatMap { $0.isEmpty ? nil : $0 } ?? fields["system"],
            architecture: fields["architecture"],
            processor: fields["processor"],
            logicalCores: cores,
            remoteKernel: kernel,
            linux: kernel == "Linux" ? LinuxHostDetails(fields: fields, records: records) : nil,
            platformOverview: kernel == "Darwin" || kernel == "Windows"
                ? SSHPlatformOverview(fields: fields, records: records) : nil,
            uptime: fields["uptime"].flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
            swapUsed: fields["swapUsed"].flatMap(UInt64.init)
        )
    }

    fileprivate static func systemString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, (2...4096).contains(size) else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0, size > 1 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self)
        return value.isEmpty ? nil : value
    }
}

struct LocalHostDetails {
    let host: HostDetails
    let model: String?
    let regulatoryModel: String?
    let manufactureDate: Date?
    let processorDescription: String?
    let gpuDescriptions: [String]
    let uptime: TimeInterval
    let physicalMemory: UInt64
    let memoryType: String?
    let startupDisk: URLResourceValues?
    let systemIntegrityProtection: LocalSecurityStatus
    let activationLock: LocalSecurityStatus
    let supportsNestedVirtualization: Bool

    static func read() async -> Self {
        async let hardwareReport = LocalHardwareReport.read()
        async let sipStatus = LocalSecurityStatus.readSystemIntegrityProtection()
        let process = ProcessInfo.processInfo
        let host = HostDetails.readLocal()
        let disk = try? URL(fileURLWithPath: "/", isDirectory: true).resourceValues(forKeys: [
            .volumeNameKey, .volumeLocalizedFormatDescriptionKey
        ])
        let supportsNestedVirtualization = if #available(macOS 15.0, *) {
            VZGenericPlatformConfiguration.isNestedVirtualizationSupported
        } else {
            false
        }
        let report = await hardwareReport
        return Self(
            host: host,
            model: HostDetails.systemString("hw.model"),
            regulatoryModel: LocalRegulatoryInfo.modelNumber(),
            manufactureDate: LocalRegulatoryInfo.manufactureDate(),
            processorDescription: processorDescription(for: host),
            gpuDescriptions: MTLCopyAllDevices().map { device in
                gpuDescription(device, coreCount: report?.gpuCoreCount(named: device.name))
            },
            uptime: process.systemUptime,
            physicalMemory: process.physicalMemory,
            memoryType: report?.memoryType,
            startupDisk: disk,
            systemIntegrityProtection: await sipStatus,
            activationLock: report?.activationLock ?? .unknown,
            supportsNestedVirtualization: supportsNestedVirtualization
        )
    }

    private static func processorDescription(for host: HostDetails) -> String? {
        guard let cores = host.logicalCores, cores > 0 else { return host.processor }
        let detail = coreDescription(total: cores) ?? String(localized: "\(cores) logical cores")
        guard let processor = host.processor else { return detail }
        return String(localized: "\(processor) (\(detail))")
    }

    private static func coreDescription(total: Int) -> String? {
        guard let levels = systemInt("hw.nperflevels"), levels > 1 else { return nil }
        var remaining = total
        var groups: [String] = []
        for level in 0..<levels {
            let key = "hw.perflevel\(level)"
            guard let count = systemInt("\(key).logicalcpu"), (0...remaining).contains(count) else { return nil }
            if count == 0 { continue }
            switch HostDetails.systemString("\(key).name") {
            case "Super": groups.append(String(localized: "\(count) super cores"))
            case "Performance": groups.append(String(localized: "\(count) performance cores"))
            case "Efficiency": groups.append(String(localized: "\(count) efficiency cores"))
            default: return nil
            }
            remaining -= count
        }
        guard remaining == 0 else { return nil }
        let locale = Bundle.main.preferredLocalizations.first.map { Locale(identifier: $0) } ?? .current
        return groups.formatted(.list(type: .and).locale(locale))
    }

    private static func systemInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0,
              size == MemoryLayout<Int32>.size else { return nil }
        return Int(value)
    }

    private static func gpuDescription(_ device: any MTLDevice, coreCount: Int?) -> String {
        let metal: String
        if #available(macOS 26.0, *), device.supportsFamily(.metal4) {
            metal = "Metal 4"
        } else if device.supportsFamily(.metal3) {
            metal = "Metal 3"
        } else {
            metal = String(localized: "Metal 2 or earlier")
        }
        let detail = coreCount.map { String(localized: "\($0) cores, \(metal)") } ?? metal
        return String(localized: "\(device.name) (\(detail))")
    }
}

enum LocalSecurityStatus {
    case enabled, disabled, unknown

    var title: String? {
        switch self {
        case .enabled: String(localized: "Enabled")
        case .disabled: String(localized: "Disabled")
        case .unknown: nil
        }
    }

    fileprivate static func readSystemIntegrityProtection() async -> Self {
        let prefix = "System Integrity Protection status: "
        guard let output = try? await CommandRunner.run(
            "/usr/bin/env", arguments: ["LC_ALL=C", "LANG=C", "/usr/bin/csrutil", "status"], timeout: 3
        ), let text = try? output.checkedText(),
           let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(prefix) }) else {
            return .unknown
        }
        switch line.dropFirst(prefix.count).prefix(while: \.isLetter) {
        case "enabled": return .enabled
        case "disabled": return .disabled
        default: return .unknown
        }
    }
}

private struct LocalHardwareReport: Decodable {
    private let hardware: [Hardware]?
    private let memory: [Memory]?
    private let displays: [GPU]?

    private enum CodingKeys: String, CodingKey {
        case hardware = "SPHardwareDataType"
        case memory = "SPMemoryDataType"
        case displays = "SPDisplaysDataType"
    }

    private struct Hardware: Decodable {
        let activationLock: String?

        private enum CodingKeys: String, CodingKey {
            case activationLock = "activation_lock_status"
        }
    }

    private struct Memory: Decodable {
        let type: String?
        let items: [Memory]?

        private enum CodingKeys: String, CodingKey {
            case type = "dimm_type"
            case items = "_items"
        }

        var installedTypes: [String] {
            let nested = items?.flatMap(\.installedTypes) ?? []
            guard let type = type?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !["", "empty", "unknown"].contains(type.lowercased()) else { return nested }
            return [type] + nested
        }
    }

    private struct GPU: Decodable {
        let name: String?
        let coreCount: Int?

        private enum CodingKeys: String, CodingKey {
            case model = "sppci_model"
            case name = "_name"
            case coreCount = "sppci_cores"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? values.decode(String.self, forKey: .model))
                ?? (try? values.decode(String.self, forKey: .name))
            coreCount = (try? values.decode(Int.self, forKey: .coreCount))
                ?? (try? values.decode(String.self, forKey: .coreCount)).flatMap(Int.init)
        }
    }

    var memoryType: String? {
        let types = Set(memory?.flatMap(\.installedTypes) ?? [])
        return types.isEmpty ? nil : types.sorted().joined(separator: " / ")
    }

    var activationLock: LocalSecurityStatus {
        switch hardware?.first?.activationLock {
        case "activation_lock_enabled": .enabled
        case "activation_lock_disabled": .disabled
        default: .unknown
        }
    }

    func gpuCoreCount(named name: String) -> Int? {
        guard let matches = displays?.filter({ $0.name == name }), matches.count == 1,
              let cores = matches.first?.coreCount, cores > 0 else { return nil }
        return cores
    }

    static func read() async -> Self? {
        guard let output = try? await CommandRunner.run(
            "/usr/sbin/system_profiler",
            arguments: ["-json", "-detailLevel", "basic", "-timeout", "4",
                        "SPHardwareDataType", "SPMemoryDataType", "SPDisplaysDataType"],
            timeout: 5
        ), output.status == 0 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: output.stdout)
    }
}
