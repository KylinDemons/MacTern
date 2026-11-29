import Darwin
import Foundation
import Metal

struct HostDetails {
    let name: String?
    let system: String?
    let architecture: String?
    let processor: String?
    let logicalCores: Int?
    let supportsMetrics: Bool

    static func read(_ host: HostProfile, using ssh: OpenSSH) async throws -> Self {
        if host.kind == .local { return readLocal() }
        return try decode(await ssh.run(remoteCommand, on: host))
    }

    fileprivate static func readLocal() -> Self {
        let process = ProcessInfo.processInfo
        let version = process.operatingSystemVersion
        return Self(
            name: process.hostName,
            system: "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            architecture: systemString("hw.machine"),
            processor: systemString("machdep.cpu.brand_string"),
            logicalCores: process.activeProcessorCount,
            supportsMetrics: true
        )
    }

    static let remoteCommand = #"""
    export LC_ALL=C
    kernel=$(uname -s) || exit 1
    printf 'kernel=%s\nname=%s\narchitecture=%s\n' "$kernel" "$(uname -n)" "$(uname -m)"
    printf 'system=%s %s\n' "$kernel" "$(uname -r)"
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
    elif [ "$kernel" = Darwin ]; then
        printf 'distribution=%s %s\n' "$(sw_vers -productName)" "$(sw_vers -productVersion)"
        printf 'processor=%s\n' "$(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
    fi
    cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || cores=$(grep -c '^cpu[0-9]' /proc/stat 2>/dev/null)
    printf 'cores=%s\n' "$cores"
    """#

    static func decode(_ output: String) throws -> Self {
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { fields[String(pair[0])] = value }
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
            supportsMetrics: kernel == "Linux"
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
    let processorDescription: String?
    let gpuDescriptions: [String]
    let uptime: TimeInterval
    let physicalMemory: UInt64
    let swap: xsw_usage?
    let startupDisk: URLResourceValues?

    static func read() async -> Self {
        let process = ProcessInfo.processInfo
        let host = HostDetails.readLocal()
        let disk = try? URL(fileURLWithPath: "/", isDirectory: true).resourceValues(forKeys: [
            .volumeNameKey, .volumeLocalizedFormatDescriptionKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey
        ])
        return Self(
            host: host,
            model: HostDetails.systemString("hw.model"),
            processorDescription: processorDescription(for: host),
            gpuDescriptions: MTLCopyAllDevices().map(gpuDescription),
            uptime: process.systemUptime,
            physicalMemory: process.physicalMemory,
            swap: MacMemory.readSwapUsage(),
            startupDisk: disk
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

    private static func gpuDescription(_ device: any MTLDevice) -> String {
        let metal: String
        if #available(macOS 26.0, *), device.supportsFamily(.metal4) {
            metal = "Metal 4"
        } else if device.supportsFamily(.metal3) {
            metal = "Metal 3"
        } else {
            metal = String(localized: "Metal 2 or earlier")
        }
        return String(localized: "\(device.name) (\(metal))")
    }
}
