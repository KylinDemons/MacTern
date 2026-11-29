import Darwin
import Foundation

struct HostDetails {
    let name: String?
    let system: String?
    let architecture: String?
    let processor: String?
    let logicalCores: Int?
    let supportsMetrics: Bool

    static func read(_ host: HostProfile, using ssh: OpenSSH) async throws -> Self {
        if host.kind == .local {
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
        return try decode(await ssh.run(remoteCommand, on: host))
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

    private static func systemString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, (2...4096).contains(size) else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0, size > 1 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self)
        return value.isEmpty ? nil : value
    }
}
