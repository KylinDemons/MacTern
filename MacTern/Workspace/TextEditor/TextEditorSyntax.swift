import AppKit

enum TextEditorSyntax: Sendable {
    case cFamily, shell, python, lua, json, yaml, configuration, markup, log, plain

    enum Token {
        case comment, string, keyword, number, key, error

        var color: NSColor {
            switch self {
            case .comment: .secondaryLabelColor
            case .string: .systemRed
            case .keyword: .systemPurple
            case .number: .systemOrange
            case .key: .systemTeal
            case .error: .systemRed
            }
        }
    }

    init(fileName: String, text: String) {
        let name = fileName.lowercased()
        switch (name as NSString).pathExtension {
        case "swift", "c", "cpp", "cc", "h", "hpp", "m", "mm", "rs", "go", "java", "js", "jsx", "ts", "tsx", "css":
            self = .cFamily
        case "sh", "bash", "zsh", "fish": self = .shell
        case "py": self = .python
        case "lua": self = .lua
        case "json", "jsonc": self = .json
        case "yml", "yaml": self = .yaml
        case "ini", "toml", "conf", "cfg", "cnf", "env", "properties", "desktop", "service", "socket", "timer", "mount":
            self = .configuration
        case "xml", "html", "xhtml", "plist", "svg": self = .markup
        case "log": self = .log
        default:
            let prefix = String(text.prefix(4096)).trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = prefix.prefix { !$0.isNewline }.lowercased()
            if firstLine.hasPrefix("#!") {
                self = firstLine.contains("python") ? .python : .shell
            } else if prefix.hasPrefix("{") || prefix.hasPrefix("[{") {
                self = .json
            } else if prefix.hasPrefix("<?xml") || prefix.lowercased().hasPrefix("<!doctype") {
                self = .markup
            } else if name.hasSuffix("_config") || name.hasSuffix("rc") || name == "fstab" || name == "hosts"
                        || prefix.range(of: #"(?m)^\s*[\w.-]+\s*="#, options: .regularExpression) != nil {
                self = .configuration
            } else {
                self = .plain
            }
        }
    }

    func highlights(in text: String) -> [(NSRange, Token)] {
        let regex = Self.grammars[self]
        let length = text.utf16.count
        var highlights: [(NSRange, Token)] = []
        regex?.enumerateMatches(in: text, range: NSRange(location: 0, length: length)) { match, _, _ in
            guard let match else { return }
            for (index, token) in Self.tokens.enumerated() {
                let range = match.range(at: index + 1)
                if range.location != NSNotFound {
                    highlights.append((range, token))
                    break
                }
            }
        }
        return highlights
    }

    private static let tokens: [Token] = [.comment, .string, .keyword, .number, .key, .error]

    private static let grammars: [Self: NSRegularExpression] = {
        let quotes = #""(?:\\[^\r\n]|[^"\\\r\n])*"|'(?:\\[^\r\n]|[^'\\\r\n])*'"#
        let number = #"(?<![\w.])[+-]?(?:0[xX][\da-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)(?![\w.])"#
        let key = #"^[ \t]*[\w.\-]+(?=[ \t]*(?:=|:|[ \t]+\S))|^[ \t]*\[[^\]\r\n]+\]"#
        let literals = #"\b(?:true|false|null|nil|yes|no|on|off|True|False|None)\b"#
        let control = #"\b(?:if|else|elif|for|while|return|break|continue|match|case|switch|default|try|catch|throw|throws|do|defer|await|async|import|from|in)\b"#
        let declaration = #"\b(?:public|private|internal|protected|static|const|let|var|auto|func|fn|function|struct|class|enum|protocol|extension|typealias|interface|package|namespace|using|new|def|self|super|init|guard)\b"#
        func compile(_ comment: String = "(?!)", _ string: String = "(?!)", _ keyword: String = "(?!)",
                     _ numeric: String = "(?!)", _ keys: String = "(?!)", _ error: String = "(?!)") -> NSRegularExpression {
            // Each alternative has one capture so strings and comments shield their contents.
            try! NSRegularExpression(pattern: [comment, string, keyword, numeric, keys, error]
                .map { "(\($0))" }.joined(separator: "|"), options: [.anchorsMatchLines])
        }
        return [
            .cFamily: compile(#"//[^\r\n]*|/\*[\s\S]*?\*/"#, quotes, [literals, control, declaration].joined(separator: "|"), number),
            .shell: compile(#"(?<!\S)#[^\r\n]*"#, quotes, control + #"|\b(?:then|fi|done|esac|export|local|function|set)\b"#,
                            number, #"\$\{[^}\r\n]+\}|\$[\w@?#*!-]+|\b\w+(?==)"#),
            .python: compile(#"#[^\r\n]*"#, #""""[\s\S]*?"""|'''[\s\S]*?'''|"# + quotes,
                             [literals, control, declaration].joined(separator: "|"), number),
            .lua: compile(#"--\[\[[\s\S]*?\]\]|--[^\r\n]*"#, quotes,
                          literals + "|" + control + #"|\b(?:local|function|repeat|until|then|end|and|or|not)\b"#, number),
            .json: compile(#"//[^\r\n]*|/\*[\s\S]*?\*/"#, #""(?:\\[^\r\n]|[^"\\\r\n])*"(?![ \t]*:)"#,
                           literals, number, #""(?:\\[^\r\n]|[^"\\\r\n])*"(?=[ \t]*:)"#),
            .yaml: compile(#"(?<!\S)#[^\r\n]*"#, quotes, literals, number, #"^[ \t]*(?:-\s+)?[\w.\-]+(?=[ \t]*:)"#),
            .configuration: compile(#"(?<!\S)#[^\r\n]*|^[ \t]*;[^\r\n]*"#, quotes, literals, number, key),
            .markup: compile(#"<!--[\s\S]*?-->"#, quotes, #"</?[\w:.-]+|/?>|<\?[\w:.-]+"#, number, #"\b[\w:.-]+(?==)"#),
            .log: compile("(?!)", quotes, #"(?i)\b(?:info|debug|warn(?:ing)?|notice)\b"#, number, "(?!)",
                          #"(?i)\b(?:error|fatal|critical|emergency|failed|panic)\b"#)
        ]
    }()
}
