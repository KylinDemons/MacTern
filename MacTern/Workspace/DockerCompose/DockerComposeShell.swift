import Foundation

enum DockerComposeShell {
    static func commands(in input: String, forCompose: Bool = true) throws -> [[String]] {
        let source = input.replacingOccurrences(of: "\r\n", with: "\n")
        var index = source.startIndex
        var commands: [[String]] = []
        var words: [String] = []
        var word = ""
        var hasWord = false
        var quote: Character?

        func finishWord() {
            if hasWord { words.append(word) }
            word = ""
            hasWord = false
        }

        func finishCommand() {
            finishWord()
            if !words.isEmpty { commands.append(words) }
            words.removeAll()
        }

        while index < source.endIndex {
            let char = source[index]
            source.formIndex(after: &index)
            if char == "\\" && quote != "'" {
                guard index < source.endIndex else { throw DockerComposeError.shellQuoting }
                let next = source[index]
                if quote == "\"" && !"\\\"$`\n".contains(next) {
                    word.append(char)
                } else {
                    source.formIndex(after: &index)
                    if next != "\n" {
                        word += next == "$" && forCompose ? "$$" : String(next)
                        hasWord = true
                    }
                }
            } else if let current = quote, current == char {
                quote = nil
            } else if quote == nil && (char == "'" || char == "\"") {
                quote = char
                hasWord = true
            } else if forCompose && quote == nil && !hasWord && char == "#" {
                index = source[index...].firstIndex(of: "\n") ?? source.endIndex
            } else if quote == nil && forCompose && (char == "\n" || char == ";") {
                finishCommand()
            } else if quote == nil && char.isWhitespace {
                finishWord()
            } else if forCompose && quote == nil && "&|<>()".contains(char) {
                throw DockerComposeError.shellSyntax
            } else if forCompose && quote != "'" && char == "$" {
                if source[index...].hasPrefix("(pwd)") {
                    word += "${PWD}"
                    index = source.index(index, offsetBy: 5)
                } else if let expansion = variable(in: source, from: index) {
                    word += expansion.expression
                    index = expansion.end
                } else if index < source.endIndex && "({!?*@$#0123456789-".contains(source[index]) {
                    throw DockerComposeError.shellSyntax
                } else {
                    word.append(char)
                }
                hasWord = true
            } else {
                if forCompose && quote != "'" && char == "`" { throw DockerComposeError.shellSyntax }
                word += forCompose && char == "$" ? "$$" : String(char)
                hasWord = true
            }
        }
        guard quote == nil else { throw DockerComposeError.shellQuoting }
        finishCommand()
        return commands
    }

    static func arguments(in command: String) throws -> [String] {
        try commands(in: command, forCompose: false).first ?? []
    }

    static func quote(_ argument: String) -> String {
        if !argument.isEmpty, argument.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                "_./:@%+,=-".utf8.contains($0)
        }) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func composeArgument(_ value: String) -> (argument: String, unsupportedExpansion: Bool) {
        var parts: [String] = []
        var literal = ""
        var index = value.startIndex
        var unsupported = false
        while index < value.endIndex {
            let char = value[index]
            value.formIndex(after: &index)
            guard char == "$", index < value.endIndex else {
                literal.append(char)
                continue
            }
            if value[index] == "$" {
                literal.append("$")
                value.formIndex(after: &index)
            } else if let expansion = variable(in: value, from: index) {
                if !literal.isEmpty { parts.append(quote(literal)) }
                literal = ""
                parts.append("\"\(expansion.expression)\"")
                index = expansion.end
            } else if value[index] == "{" {
                unsupported = true
                let end = endOfBracedExpression(in: value, from: index)
                literal += "$" + value[index..<end]
                index = end
            } else {
                literal.append("$")
            }
        }
        if !literal.isEmpty || parts.isEmpty { parts.append(quote(literal)) }
        return (parts.joined(), unsupported)
    }

    private static func endOfBracedExpression(in source: String, from start: String.Index) -> String.Index {
        var depth = 0
        for index in source.indices[start...] {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 { return source.index(after: index) }
            }
        }
        return source.endIndex
    }

    // Restrict parameter operands to literal text so emitting a Docker command cannot turn
    // YAML text into shell command substitution or arithmetic expansion.
    private static func variable(in source: String, from start: String.Index)
        -> (expression: String, end: String.Index)? {
        let remainder = source[start...]
        let braced = remainder.first == "{"
        let nameStart = braced ? source.index(after: start) : start
        let name = source[nameStart...].prefix { char in
            char.isASCII && (char.isLetter || char.isNumber || char == "_")
        }
        guard let first = name.first, !first.isNumber else { return nil }
        let end = name.endIndex
        if !braced { return ("${\(name)}", end) }
        guard let close = source[end...].firstIndex(of: "}") else { return nil }
        let modifier = source[end..<close]
        if !modifier.isEmpty {
            guard let op = [":-", ":?", ":+", "-", "?", "+"].first(where: { modifier.hasPrefix($0) }),
                  modifier.dropFirst(op.count).allSatisfy({ !"\"\\$`{}\n\r".contains($0) }) else { return nil }
        }
        return ("${\(name)\(modifier)}", source.index(after: close))
    }

    static func csvFields(_ text: String) throws -> [(key: String, value: String?)] {
        var result: [String] = []
        var field = ""
        var quoted = false
        var closedQuote = false
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            text.formIndex(after: &index)
            if quoted {
                if char != "\"" {
                    field.append(char)
                } else if index < text.endIndex && text[index] == "\"" {
                    field.append(char)
                    text.formIndex(after: &index)
                } else {
                    quoted = false
                    closedQuote = true
                }
            } else if char == "," {
                result.append(field)
                field = ""
                closedQuote = false
            } else if char == "\"" && field.isEmpty && !closedQuote {
                quoted = true
            } else {
                guard !closedQuote && char != "\"" else { throw DockerComposeError.invalidCSV }
                field.append(char)
            }
        }
        guard !quoted else { throw DockerComposeError.invalidCSV }
        result.append(field)
        return result.map { entry in
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), parts.count == 2 ? String(parts[1]) : nil)
        }
    }

    static func csv(_ fields: [String]) -> String {
        fields.map { field in
            guard field.contains(where: { ",\"\n\r".contains($0) }) else { return field }
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: ",")
    }
}
