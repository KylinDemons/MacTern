import Foundation

enum NFTablesInventory {
    // The nft CLI can expose tables owned by a higher-level firewall. Use that
    // manager for changes while it is active, including if both are installed.
    private static let managerCheck = #"""
        managed_firewall_active() {
            if command -v firewall-cmd >/dev/null 2>&1; then
                firewall-cmd --state >/dev/null 2>&1
                [ "$?" = 252 ] || return 0
            fi
            if command -v ufw >/dev/null 2>&1; then
                status=$(ufw status 2>/dev/null) || return 0
                [ "$status" = 'Status: inactive' ] || return 0
            fi
            return 1
        }
        """#

    static let readCommand = managerCheck + "\n" + #"""
        if managed_firewall_active; then printf 'managed\n'; else printf 'native\n'; fi
        exec nft --json --handle --stateless list ruleset
        """#

    static let writeCommand = managerCheck + "\n" + #"""
        if managed_firewall_active; then
            exit 78
        fi
        printf '%s\n' "$1" | nft --json --file -
        """#

    static let managedNotice: LocalizedStringResource =
        "Use firewalld or UFW to edit rules while either firewall manager is active."

    static func parse(_ text: String) throws -> FirewallInventory {
        guard let newline = text.firstIndex(of: "\n") else { throw FirewallManager.unreadableOutput }
        let mode = text[..<newline]
        guard mode == "native" || mode == "managed" else { throw FirewallManager.unreadableOutput }
        let writable = mode == "native"
        let data = Data(text[text.index(after: newline)...].utf8)
        guard let document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = document["nftables"] as? [[String: Any]] else { throw FirewallManager.unreadableOutput }

        struct ChainLocation: Hashable {
            let family: String
            let table: String
            let chain: String

            init?(_ object: [String: Any], nameKey: String) {
                guard let family = object["family"] as? String, let table = object["table"] as? String,
                      let chain = object[nameKey] as? String else { return nil }
                self.family = family
                self.table = table
                self.chain = chain
            }
        }

        var rulesByChain: [ChainLocation: [[String: Any]]] = [:]
        for entry in entries {
            guard let rule = entry["rule"] as? [String: Any],
                  let location = ChainLocation(rule, nameKey: "chain") else { continue }
            rulesByChain[location, default: []].append(rule)
        }
        let chainEntries = entries.compactMap { $0["chain"] as? [String: Any] }
        var groups: [FirewallGroup] = []
        for entry in chainEntries {
            guard let location = ChainLocation(entry, nameKey: "name") else { continue }
            let chain = NFTChain(family: location.family, table: location.table, name: location.chain,
                                 handle: entry["handle"] as? UInt64)
            let type = entry["type"] as? String
            let hook = entry["hook"] as? String
            let canEdit = writable && chain.supportsInputRules && type == "filter" && hook == "input"
            let rules = (rulesByChain[location] ?? []).enumerated().map { index, rule in
                let expressions = rule["expr"] as? [[String: Any]] ?? []
                let expression = expressions.map(describe).joined(separator: " ")
                let handle = rule["handle"] as? UInt64
                let removal: FirewallRule.Removal?
                if canEdit, let handle, let signature = try? JSONSerialization.data(withJSONObject: rule, options: .sortedKeys) {
                    removal = .nftables(handle: handle, signature: signature)
                } else {
                    removal = nil
                }
                return FirewallRule(id: index, title: expression.isEmpty ? compactJSON(rule) : expression,
                                    kind: "Rule", detail: rule["comment"] as? String, removal: removal)
            }
            let fields: [(LocalizedStringResource, Any?)] = [
                ("Type", type), ("Hook", hook), ("Priority", entry["prio"]), ("Policy", entry["policy"])
            ]
            let facts: [FirewallGroup.Fact] = fields.compactMap { label, value in
                value.map { .init(title: label, value: String(describing: $0)) }
            }
            groups.append(.init(id: .chain(chain), facts: facts, rules: rules, acceptsRules: canEdit))
        }
        if writable, !groups.contains(where: \.acceptsRules) {
            let nameTaken = entries.compactMap { $0["table"] as? [String: Any] }
                .contains { $0["family"] as? String == NFTChain.newInput.family && $0["name"] as? String == NFTChain.newInput.table }
            if !nameTaken { groups.append(.init(id: .newInputChain, rules: [])) }
        }
        let hasObjects = entries.contains { $0["metainfo"] == nil }
        let pretty = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return FirewallInventory(status: hasObjects ? .loaded : .empty, groups: groups,
                                 preferredGroup: groups.first(where: \.acceptsRules)?.id,
                                 notice: writable ? nil : managedNotice, nativeOutput: String(decoding: pretty, as: UTF8.self))
    }

    static func addCommand(_ rule: FirewallPortRule, chain: NFTChain, createChain: Bool) throws -> String {
        var expressions: [[String: Any]] = []
        if let address = rule.source {
            let family = address.family == .ipv4 ? "ip" : "ip6"
            guard chain.family == "inet" || chain.family == family else {
                throw MacTernError(message: String(localized: "The source address family does not match the selected chain."))
            }
            let value: Any
            if let length = address.prefixLength {
                value = ["prefix": ["addr": address.address, "len": length] as [String: Any]]
            } else {
                value = address.address
            }
            expressions.append(match(family, field: "saddr", value: value))
        }
        let range = rule.ports.range
        let ports: Any = range.lowerBound == range.upperBound ? range.lowerBound
            : ["range": [range.lowerBound, range.upperBound]]
        expressions.append(match(rule.transport.rawValue, field: "dport", value: ports))
        expressions.append([rule.action.nft: NSNull()])

        let placement = rule.insertAtStart ? "insert" : "add"
        let add = [placement: ["rule": ["family": chain.family, "table": chain.table,
                                         "chain": chain.name, "expr": expressions] as [String: Any]]]
        guard createChain else { return try batch([add]) }

        // nft applies this batch atomically. create also rejects a name collision
        // with a table added after the ruleset was read.
        let table = ["family": chain.family, "name": chain.table]
        let input: [String: Any] = ["family": chain.family, "table": chain.table, "name": chain.name,
                                    "type": "filter", "hook": "input", "prio": 0, "policy": "accept"]
        return try batch([["create": ["table": table]], ["create": ["chain": input]], add])
    }

    static func deleteCommand(_ handle: UInt64, chain: NFTChain) throws -> String {
        let rule: [String: Any] = ["family": chain.family, "table": chain.table, "chain": chain.name, "handle": handle]
        return try batch([["delete": ["rule": rule]]])
    }

    private static func match(_ protocolName: String, field: String, value: Any) -> [String: Any] {
        ["match": ["op": "==", "left": ["payload": ["protocol": protocolName, "field": field]], "right": value]]
    }

    private static func batch(_ commands: [[String: Any]]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["nftables": commands])
        return String(decoding: data, as: UTF8.self)
    }

    private static func describe(_ expression: [String: Any]) -> String {
        guard expression.count == 1, let (key, value) = expression.first else { return compactJSON(expression) }
        let fields = value as? [String: Any]
        switch key {
        case "match":
            guard let fields, let op = fields["op"] as? String,
                  let left = fields["left"], let right = fields["right"] else { break }
            let comparison = op == "==" || op == "in" ? "" : "\(op) "
            return "\(operand(left)) \(comparison)\(operand(right))"
        case "accept", "drop", "return", "continue", "counter":
            return key
        case "reject" where value is NSNull:
            return key
        case "jump", "goto":
            if let target = fields?["target"] as? String { return "\(key) \(target)" }
        default:
            break
        }
        return compactJSON(expression)
    }

    private static func operand(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        if let values = value as? [Any] { return "{ \(values.map(operand).joined(separator: ", ")) }" }
        guard let object = value as? [String: Any], object.count == 1, let (key, item) = object.first else {
            return compactJSON(value)
        }
        if key == "range", let values = item as? [Any] { return values.map(operand).joined(separator: "-") }
        if key == "set", item is [Any] { return operand(item) }
        guard let fields = item as? [String: Any] else { return compactJSON(value) }
        switch key {
        case "payload":
            if let protocolName = fields["protocol"] as? String, let field = fields["field"] as? String {
                return "\(protocolName) \(field)"
            }
        case "ct", "meta":
            if let name = fields["key"] as? String { return "\(key) \(name)" }
        case "prefix":
            if let address = fields["addr"], let length = fields["len"] { return "\(operand(address))/\(operand(length))" }
        default:
            break
        }
        return compactJSON(value)
    }

    private static func compactJSON(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) else {
            return String(describing: value)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
