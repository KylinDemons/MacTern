import Foundation
import Network

struct LinuxNetworkInterface: Codable, Identifiable {
    struct IPv6: Codable, Identifiable {
        let value: String
        let temporary: Bool

        var id: String { value }

        fileprivate enum Scope: Int {
            case global, uniqueLocal, linkLocal, other

            var label: String? {
                switch self {
                case .global: "GUA"
                case .uniqueLocal: "ULA"
                case .linkLocal: "LLA"
                case .other: nil
                }
            }
        }

        fileprivate var scope: Scope {
            let host = value.split(separator: "/", maxSplits: 1).first.map(String.init) ?? value
            guard let bytes = IPv6Address(host)?.rawValue else { return .other }
            if bytes[0] & 0xe0 == 0x20 { return .global }
            if bytes[0] & 0xfe == 0xfc { return .uniqueLocal }
            if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { return .linkLocal }
            return .other
        }

        var description: String {
            let annotation = switch (scope.label, temporary) {
            case (let label?, true): String(localized: "\(label), temporary")
            case (nil, true): String(localized: "Temporary IPv6 Address")
            case (let label, false): label
            }
            guard let annotation else { return value }
            return String(localized: "\(value) (\(annotation))")
        }
    }

    let name: String
    private(set) var macAddress: String?
    private(set) var ipv4: [String] = []
    private(set) var ipv6Addresses: [IPv6] = []

    var id: String { name }

    private init(name: String, macAddress: String? = nil) {
        self.name = name
        self.macAddress = macAddress
    }

    private enum CodingKeys: String, CodingKey {
        case name, macAddress, ipv4, ipv6Addresses
    }

    private enum LegacyKey: String, CodingKey { case ipv6 }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        macAddress = try fields.decodeIfPresent(String.self, forKey: .macAddress)
        ipv4 = try fields.decode([String].self, forKey: .ipv4).sorted()
        if let addresses = try fields.decodeIfPresent([IPv6].self, forKey: .ipv6Addresses) {
            ipv6Addresses = addresses
        } else {
            let legacy = try decoder.container(keyedBy: LegacyKey.self)
            ipv6Addresses = try legacy.decodeIfPresent([String].self, forKey: .ipv6)?.map {
                IPv6(value: $0, temporary: false)
            } ?? []
        }
        sortIPv6Addresses()
    }

    private mutating func sortIPv6Addresses() {
        ipv6Addresses = ipv6Addresses.map { ($0, $0.scope.rawValue) }.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            if lhs.0.temporary != rhs.0.temporary { return lhs.0.temporary }
            return lhs.0.value < rhs.0.value
        }.map(\.0)
    }

    static func collect(from records: [String: [String]]) -> [Self] {
        var interfaces: [String: Self] = [:]
        for record in records["overviewInterface"] ?? [] {
            let fields = record.components(separatedBy: "\t")
            guard fields.count == 2, !fields[0].isEmpty else { continue }
            interfaces[fields[0]] = Self(name: fields[0], macAddress: fields[1].isEmpty ? nil : fields[1])
        }
        for record in records["overviewAddress"] ?? [] {
            let fields = record.components(separatedBy: "\t")
            guard fields.count == 4, !fields[0].isEmpty, !fields[2].isEmpty else { continue }
            let (name, address) = (fields[0], fields[2])
            switch fields[1] {
            case "inet": interfaces[name, default: Self(name: name)].ipv4.append(address)
            case "inet6":
                interfaces[name, default: Self(name: name)].ipv6Addresses.append(
                    IPv6(value: address, temporary: fields[3] == "1")
                )
            default: continue
            }
        }
        return interfaces.values.map { interface in
            var sorted = interface
            sorted.ipv4.sort()
            sorted.sortIPv6Addresses()
            return sorted
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static let remoteProbe = #"""
    if command -v ip >/dev/null 2>&1; then
        network_links=$(ip -o link show 2>/dev/null)
        ip -o address show 2>/dev/null | awk '
            $1 ~ /^[0-9]+:$/ && ($3 == "inet" || $3 == "inet6") && $4 != "" {
                name = $2
                sub(/@.*$/, "", name)
                temporary = 0
                for (i = 5; i <= NF; i++) {
                    flag = $i
                    sub(/\\$/, "", flag)
                    if ($3 == "inet6" && flag == "temporary") temporary = 1
                    if ($i ~ /\\$/) break
                }
                printf "overviewAddress=%s\t%s\t%s\t%d\n", name, $3, $4, temporary
            }
        '
    fi

    if [ -n "${network_links:-}" ]; then
        printf '%s\n' "$network_links" | awk '
            $1 ~ /^[0-9]+:$/ {
                name = $2
                sub(/:$/, "", name)
                sub(/@.*$/, "", name)
                mac = ""
                for (i = 3; i < NF; i++) {
                    if ($i == "link/ether") { mac = $(i + 1); break }
                }
                printf "overviewInterface=%s\t%s\n", name, mac
            }
        '
    else
        for interface in /sys/class/net/*; do
            [ -e "$interface" ] || continue
            mac=
            if [ "$(cat "$interface/type" 2>/dev/null)" = 1 ]; then
                mac=$(cat "$interface/address" 2>/dev/null)
            fi
            printf 'overviewInterface=%s\t%s\n' "${interface##*/}" "$mac"
        done
    fi
    """#
}
