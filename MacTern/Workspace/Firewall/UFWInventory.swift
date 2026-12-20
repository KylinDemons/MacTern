import Foundation

enum UFWInventory {
    private static let separator = "\n@@MACTERN_UFW_ADDED@@\n"

    static let readCommand = #"""
        ufw status verbose || exit $?
        printf '\n@@MACTERN_UFW_ADDED@@\n'
        exec ufw show added
        """#

    static func parse(_ text: String) throws -> FirewallInventory {
        let sections = text.components(separatedBy: separator)
        guard sections.count == 2 else { throw FirewallManager.unreadableOutput }
        let statusLines = sections[0].split(whereSeparator: \.isNewline)
        let status: FirewallInventory.Status
        switch statusLines.first {
        case "Status: active": status = .active
        case "Status: inactive": status = .inactive
        default: throw FirewallManager.unreadableOutput
        }

        let entries = sections[1].split(whereSeparator: \.isNewline).filter { $0.hasPrefix("ufw ") }
        let rules = entries.enumerated().map { index, line in
            let specification = String(line.dropFirst("ufw ".count))
            return FirewallRule(id: index, title: specification, kind: "Rule",
                                removal: arguments(specification).map { .ufw(arguments: $0) })
        }
        let summary = statusLines.dropFirst()
            .filter { $0.hasPrefix("Default:") || $0.hasPrefix("Logging:") }
            .joined(separator: "\n")
        return FirewallInventory(status: status, groups: [.init(id: .ufw, rules: rules)],
                                 summary: summary, nativeOutput: sections.joined(separator: "\n"))
    }

    static func addArguments(_ rule: FirewallPortRule) -> [String] {
        let placement = rule.insertAtStart ? ["insert", "1"] : []
        let otherHost = rule.source?.value ?? "any"
        let port = rule.ports.text(separator: ":")
        let endpoints = rule.direction == .inbound ? ["from", otherHost, "to", "any", "port", port]
            : ["from", "any", "to", otherHost, "port", port]
        return placement + [rule.action.ufw, rule.direction.rawValue, "proto", rule.transport.rawValue] + endpoints
    }

    // Split UFW's displayed command into arguments without executing it as shell code.
    private static func arguments(_ specification: String) -> [String]? {
        var result: [String] = []
        var word = ""
        var quote: Character?
        var escaped = false
        for character in specification {
            if escaped {
                word.append(character)
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
            } else if let currentQuote = quote {
                if character == currentQuote { quote = nil } else { word.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character.isWhitespace {
                if !word.isEmpty {
                    result.append(word)
                    word = ""
                }
            } else {
                word.append(character)
            }
        }
        guard quote == nil, !escaped else { return nil }
        if !word.isEmpty { result.append(word) }

        let verb = result.first == "route" ? result.dropFirst().first : result.first
        guard let verb, ["allow", "deny", "reject", "limit"].contains(verb),
              !result.contains(where: { $0.hasPrefix("-") }) else { return nil }
        return result
    }
}
