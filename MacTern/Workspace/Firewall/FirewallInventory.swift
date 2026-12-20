import Darwin
import Foundation

enum FirewallBackend: String, CaseIterable, Identifiable, Sendable {
    case firewalld, ufw, nftables

    var id: Self { self }
    var name: String { self == .ufw ? "UFW" : rawValue }
}

enum FirewalldScope: String, CaseIterable, Identifiable, Sendable {
    case runtime, permanent

    var id: Self { self }
    var title: LocalizedStringResource {
        switch self {
        case .runtime: "Runtime"
        case .permanent: "Permanent"
        }
    }

    var arguments: [String] { self == .permanent ? ["--permanent"] : [] }
}

struct FirewallDetection: Sendable {
    let installed: [FirewallBackend]
    let preferred: FirewallBackend?
    let sshPort: Int?
}

struct FirewallInventory: Sendable {
    enum Status: Sendable {
        case active, inactive, loaded, empty

        var title: LocalizedStringResource {
            switch self {
            case .active: "Active"
            case .inactive: "Inactive"
            case .loaded: "Ruleset Loaded"
            case .empty: "Empty Ruleset"
            }
        }

        var isActive: Bool { self == .active || self == .loaded }
    }

    let status: Status
    let groups: [FirewallGroup]
    var preferredGroup: FirewallGroup.ID?
    var services: [String] = []
    var summary: String?
    var notice: LocalizedStringResource?
    let nativeOutput: String
}

struct FirewallGroup: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case zone(String)
        case ufw
        case chain(NFTChain)
        case newInputChain

        var title: String {
            switch self {
            case .zone(let name): name
            case .ufw: "UFW"
            case .chain(let chain): "\(chain.family) \(chain.table) / \(chain.name)"
            case .newInputChain: "inet mactern / input"
            }
        }
    }

    struct Fact: Sendable {
        let title: LocalizedStringResource
        let value: String
    }

    let id: ID
    var facts: [Fact] = []
    let rules: [FirewallRule]
    var acceptsRules = true
}

struct FirewallRule: Identifiable, Sendable {
    enum Removal: Sendable {
        case firewalld(option: String, value: String)
        case ufw(arguments: [String])
        case nftables(handle: UInt64, signature: Data)
    }

    let id: Int
    let title: String
    let kind: LocalizedStringResource
    var detail: String?
    var removal: Removal?
}

enum FirewallRuleInput: Sendable {
    case service(String)
    case port(FirewallPortRule)
}

struct FirewallPortRule: Sendable {
    enum Direction: String, CaseIterable, Identifiable, Sendable {
        case inbound = "in", outbound = "out"

        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .inbound: "Inbound"
            case .outbound: "Outbound"
            }
        }
    }

    enum Transport: String, CaseIterable, Identifiable, Sendable {
        case tcp, udp

        var id: Self { self }
    }

    enum Action: String, CaseIterable, Identifiable, Sendable {
        case allow, drop, reject

        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .allow: "Allow"
            case .drop: "Drop"
            case .reject: "Reject"
            }
        }

        var nft: String { self == .allow ? "accept" : rawValue }
        var ufw: String { self == .drop ? "deny" : rawValue }
    }

    let ports: FirewallPortRange
    let transport: Transport
    let source: FirewallSource?
    let action: Action
    let direction: Direction
    let insertAtStart: Bool

    func validateSSH(port: Int?) throws {
        guard direction == .inbound, transport == .tcp, action != .allow else { return }
        guard let port else {
            throw MacTernError(message: String(localized: "The SSH server port could not be determined. Reconnect before adding a TCP blocking rule."))
        }
        guard !ports.range.contains(port) else {
            throw MacTernError(message: String(localized: "This rule would block the TCP port used by this SSH connection."))
        }
    }
}

struct FirewallPortRange: Sendable {
    let range: ClosedRange<Int>

    init?(_ input: String) {
        let parts = input.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        guard numbers.count == parts.count, let first = numbers.first, let last = numbers.last,
              (1...65535).contains(first), (first...65535).contains(last) else { return nil }
        range = first...last
    }

    func text(separator: String = "-") -> String {
        range.lowerBound == range.upperBound
            ? String(range.lowerBound)
            : "\(range.lowerBound)\(separator)\(range.upperBound)"
    }
}

struct FirewallSource: Sendable {
    enum Family: Sendable { case ipv4, ipv6 }

    let address: String
    let prefixLength: Int?
    let family: Family

    var value: String {
        prefixLength.map { "\(address)/\($0)" } ?? address
    }

    init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespaces)
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let first = parts.first, !first.isEmpty,
              !value.utf8.contains(0) else { return nil }
        let address = String(first)
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            family = .ipv4
        } else if inet_pton(AF_INET6, address, &v6) == 1 {
            family = .ipv6
        } else {
            return nil
        }
        if parts.count == 2 {
            let max = family == .ipv4 ? 32 : 128
            guard let prefix = Int(parts[1]), parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
                  (0...max).contains(prefix) else { return nil }
            prefixLength = prefix
        } else {
            prefixLength = nil
        }
        self.address = address
    }
}

struct NFTChain: Hashable, Sendable {
    let family: String
    let table: String
    let name: String
    let handle: UInt64?

    var supportsInputRules: Bool {
        ["ip", "ip6", "inet"].contains(family)
    }

    static let newInput = Self(family: "inet", table: "mactern", name: "input", handle: nil)
}
