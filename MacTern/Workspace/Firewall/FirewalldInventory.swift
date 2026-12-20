import Foundation

enum FirewalldInventory {
    static let readCommand = #"""
        state=$(firewall-cmd --state 2>&1)
        code=$?
        if [ "$code" = 252 ]; then
            printf 'not running\n'
            exit 0
        fi
        if [ "$code" = 253 ] && systemctl is-active --quiet firewalld 2>/dev/null; then
            state=running
        elif [ "$code" != 0 ]; then
            printf '%s\n' "$state" >&2
            exit "$code"
        fi
        default=$(firewall-cmd --get-default-zone) || exit $?
        services=$(firewall-cmd "$@" --get-services) || exit $?
        printf '%s\n%s\n%s\n' "$state" "$default" "$services"
        exec firewall-cmd "$@" --list-all-zones
        """#

    static func parse(_ text: String) throws -> FirewallInventory {
        let lines = text.components(separatedBy: "\n")
        if lines.first == "not running" {
            return FirewallInventory(status: .inactive, groups: [], nativeOutput: text)
        }
        guard lines.count >= 4, lines[0] == "running" else { throw FirewallManager.unreadableOutput }
        let defaultZone = lines[1]
        let services = lines[2].split(whereSeparator: \.isWhitespace).map(String.init).sorted()

        struct Zone {
            let name: String
            let active: Bool
            var fields: [(String, String)] = []
            var richRules: [String] = []

            func group(isDefault: Bool) -> FirewallGroup {
                var facts: [FirewallGroup.Fact] = []
                if isDefault { facts.append(.init(title: "Zone", value: String(localized: "Default Zone"))) }
                if active { facts.append(.init(title: "Bindings", value: String(localized: "Active"))) }
                var rules: [FirewallRule] = []
                for (field, value) in fields where !value.isEmpty {
                    let option: String
                    let title: LocalizedStringResource
                    switch field {
                    case "services": (option, title) = ("service", "Service")
                    case "ports": (option, title) = ("port", "Port")
                    case "interfaces", "sources", "target":
                        let label: LocalizedStringResource = switch field {
                        case "interfaces": "Interfaces"
                        case "sources": "Sources"
                        default: "Target"
                        }
                        facts.append(.init(title: label, value: value))
                        continue
                    default:
                        continue
                    }
                    for entry in value.split(whereSeparator: \.isWhitespace) {
                        let text = String(entry)
                        rules.append(.init(id: rules.count, title: text, kind: title,
                                           removal: .firewalld(option: option, value: text)))
                    }
                }
                for rule in richRules {
                    rules.append(.init(id: rules.count, title: rule, kind: "Rich Rule",
                                       removal: .firewalld(option: "rich-rule", value: rule)))
                }
                return FirewallGroup(id: .zone(name), facts: facts, rules: rules)
            }
        }

        var zones: [Zone] = []
        var inRichRules = false
        for line in lines.dropFirst(3) {
            guard let first = line.first else { continue }
            if !first.isWhitespace {
                guard let name = line.split(whereSeparator: \.isWhitespace).first else { continue }
                let flags = line.dropFirst(name.count).split { !$0.isLetter }
                zones.append(Zone(name: String(name), active: flags.contains("active")))
                inRichRules = false
                continue
            }
            guard !zones.isEmpty else { throw FirewallManager.unreadableOutput }
            let text = line.trimmingCharacters(in: .whitespaces)
            if text == "rich rules:" {
                inRichRules = true
            } else if inRichRules, text.hasPrefix("rule ") {
                zones[zones.count - 1].richRules.append(text)
            } else if let colon = text.firstIndex(of: ":") {
                inRichRules = false
                let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                zones[zones.count - 1].fields.append((String(text[..<colon]), value))
            }
        }
        guard !zones.isEmpty else { throw FirewallManager.unreadableOutput }
        let preferred = zones.first { $0.name == defaultZone && $0.active }
            ?? zones.first(where: \.active) ?? zones.first { $0.name == defaultZone } ?? zones.first
        return FirewallInventory(status: .active, groups: zones.map { $0.group(isDefault: $0.name == defaultZone) },
                                 preferredGroup: preferred.map { .zone($0.name) }, services: services,
                                 nativeOutput: lines.dropFirst(3).joined(separator: "\n"))
    }

    static func addArguments(_ input: FirewallRuleInput) -> [String] {
        switch input {
        case .service(let name):
            return ["--add-service=\(name)"]
        case .port(let rule):
            let port = rule.ports.text()
            let transport = rule.transport.rawValue
            if rule.action == .allow, rule.source == nil {
                return ["--add-port=\(port)/\(transport)"]
            }
            var parts = ["rule"]
            if let source = rule.source {
                let family = source.family == .ipv4 ? "ipv4" : "ipv6"
                parts += ["family=\"\(family)\"", "source address=\"\(source.value)\""]
            }
            parts += ["port port=\"\(port)\" protocol=\"\(transport)\"", rule.action.nft]
            return ["--add-rich-rule=\(parts.joined(separator: " "))"]
        }
    }
}
