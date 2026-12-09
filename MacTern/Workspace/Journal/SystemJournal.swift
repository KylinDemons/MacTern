import Foundation

enum JournalPriority: Int, CaseIterable, Sendable {
    case emergency, alert, critical, error, warning, notice, info, debug

    var title: LocalizedStringResource {
        switch self {
        case .emergency: LocalizedStringResource("journal.priority.emergency", defaultValue: "Emergency")
        case .alert: LocalizedStringResource("journal.priority.alert", defaultValue: "Alert")
        case .critical: LocalizedStringResource("journal.priority.critical", defaultValue: "Critical")
        case .error: LocalizedStringResource("journal.priority.error", defaultValue: "Error")
        case .warning: LocalizedStringResource("journal.priority.warning", defaultValue: "Warning")
        case .notice: LocalizedStringResource("journal.priority.notice", defaultValue: "Notice")
        case .info: LocalizedStringResource("journal.priority.info", defaultValue: "Info")
        case .debug: LocalizedStringResource("journal.priority.debug", defaultValue: "Debug")
        }
    }

    var filterTitle: LocalizedStringResource {
        self == .emergency ? title : "\(String(localized: title)) and Above"
    }
}

enum JournalTimeRange: CaseIterable, Hashable, Sendable {
    case all, hour, day, week, boot, previousBoot

    var title: LocalizedStringResource {
        switch self {
        case .all: "All Time"
        case .hour: "Last Hour"
        case .day: "Last 24 Hours"
        case .week: "Last 7 Days"
        case .boot: "Current Boot"
        case .previousBoot: "Previous Boot"
        }
    }

    var bootArgument: String? {
        switch self {
        case .boot: "--boot=0"
        case .previousBoot: "--boot=-1"
        default: nil
        }
    }

    var lookback: TimeInterval? {
        switch self {
        case .hour: 3_600
        case .day: 86_400
        case .week: 604_800
        default: nil
        }
    }
}

struct JournalQuery: Hashable, Sendable {
    var timeRange: JournalTimeRange = .all
    var priority: JournalPriority?
    var source = ""
    var message = ""

    var arguments: [String] {
        var arguments: [String] = []
        if let boot = timeRange.bootArgument { arguments.append(boot) }
        if let priority { arguments.append("--priority=\(priority.rawValue)") }
        if !message.isEmpty {
            arguments += ["--case-sensitive=no", "--grep=\(NSRegularExpression.escapedPattern(for: message))"]
        }
        if !source.isEmpty {
            arguments.append("--")
            for (index, field) in JournalEntry.sourceFields.enumerated() {
                if index > 0 { arguments.append("+") }
                arguments.append("\(field)=\(source)")
            }
        }
        return arguments
    }
}

struct JournalEntry: Identifiable, Sendable {
    static let sourceFields = [
        "USER_UNIT", "UNIT", "COREDUMP_USER_UNIT", "COREDUMP_UNIT", "_SYSTEMD_USER_UNIT",
        "_SYSTEMD_UNIT", "SYSLOG_IDENTIFIER", "_COMM"
    ]
    static let summaryFields = ["MESSAGE", "PRIORITY", "_PID", "SYSLOG_PID", "_HOSTNAME", "_TRANSPORT"] + sourceFields

    let id: String
    let date: Date
    let fields: [String: String]

    var message: String? { fields["MESSAGE"] }
    var priority: JournalPriority? { fields["PRIORITY"].flatMap(Int.init).flatMap(JournalPriority.init(rawValue:)) }
    var sources: [String] { Self.sourceFields.compactMap { fields[$0] }.filter { !$0.isEmpty } }
    var source: String? { sources.first }
    var processID: String? { fields["_PID"] ?? fields["SYSLOG_PID"] }

    fileprivate init(object: [String: Any]) throws {
        guard let cursor = object["__CURSOR"] as? String, !cursor.isEmpty,
              let timestamp = object["__REALTIME_TIMESTAMP"] as? String,
              let microseconds = UInt64(timestamp) else {
            throw SystemJournal.invalidResponse
        }
        id = cursor
        date = Date(timeIntervalSince1970: Double(microseconds) / 1_000_000)
        fields = object.mapValues(Self.displayValue)
    }

    private static func displayValue(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let bytes = value as? [UInt8] { return String(decoding: bytes, as: UTF8.self) }
        if let values = value as? [Any] { return values.map(displayValue).joined(separator: "\n") }
        if value is NSNull { return String(localized: "Journal field omitted due to its size.") }
        return String(describing: value)
    }
}

struct JournalCursor: Hashable, Sendable {
    let id: String
    let since: Date?
}

struct JournalPage: Sendable {
    let entries: [JournalEntry]
    let olderCursor: JournalCursor?
    let notice: String
}

struct JournalEntryDetail: Sendable {
    let entry: JournalEntry
    let json: String
}

struct SystemJournal: Sendable {
    static let pageSize = 100
    private static let outputLimit = 8 * 1_024 * 1_024

    let shell: SSHRemoteShell

    func page(matching query: JournalQuery, before cursor: JournalCursor?) async throws -> JournalPage {
        var options = ["--reverse", "--lines=\(Self.pageSize + 1)"]
        let since = cursor?.since ?? query.timeRange.lookback.map { Date.now.addingTimeInterval(-$0) }
        if let cursor {
            options.append("--after-cursor=\(cursor.id)")
        } else if let since {
            let seconds = Int64(since.timeIntervalSince1970.rounded(.down))
            options.append("--since=@\(seconds)")
        }

        let fieldsOption = "--output-fields=" + JournalEntry.summaryFields.joined(separator: ",")
        var output = try await run(options + [fieldsOption] + query.arguments)
        // Older systemd releases expose JSON but lack the field-selection option.
        if output.status != 0, Self.diagnostic(output).contains("unrecognized option '--output-fields") {
            output = try await run(options + query.arguments)
        }
        let diagnostic = Self.diagnostic(output)
        if query.timeRange == .previousBoot, output.status == 1,
           diagnostic.contains("No such boot ID in journal") {
            return JournalPage(entries: [], olderCursor: nil,
                               notice: String(localized: "No journal data is available for the previous boot."))
        }
        if !query.message.isEmpty, output.status != 0,
           diagnostic.contains("unrecognized option '--grep")
            || diagnostic.contains("unrecognized option '--case-sensitive")
            || diagnostic.contains("PCRE2 support is not available") {
            throw MacTernError(message: String(localized: "This host’s journalctl does not support searching messages."))
        }
        var entries = try Self.records(in: output, searching: !query.message.isEmpty).map(JournalEntry.init(object:))
        // journalctl treats --since and --after-cursor as mutually exclusive seek positions.
        if let since { entries.removeAll { $0.date < since } }
        let visible = Array(entries.prefix(Self.pageSize))
        let olderCursor = entries.count > Self.pageSize ? visible.last.map { JournalCursor(id: $0.id, since: since) } : nil
        return JournalPage(entries: visible, olderCursor: olderCursor, notice: diagnostic)
    }

    func detail(for cursor: String) async throws -> JournalEntryDetail {
        let output = try await run(["--reverse", "--lines=1", "--all", "--cursor=\(cursor)"])
        guard let object = try Self.records(in: output).first,
              let entry = try? JournalEntry(object: object), entry.id == cursor else {
            throw MacTernError(message: String(localized: "This journal entry is no longer available on the server."))
        }
        let json = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return JournalEntryDetail(entry: entry, json: String(decoding: json, as: UTF8.self))
    }

    private func run(_ arguments: [String]) async throws -> CommandOutput {
        let result = try await shell.run(Self.script, arguments, timeout: 30, outputLimit: Self.outputLimit + 1)
        if result.status == 127 {
            throw MacTernError(message: String(localized: "journalctl is unavailable on this host."))
        }
        return result
    }

    private static func records(in output: CommandOutput, searching: Bool = false) throws -> [[String: Any]] {
        let emptyMarker = Data("-- No entries --".utf8)
        let lines = output.stdout.split(separator: 10).filter { $0 != emptyMarker }
        let diagnostic = diagnostic(output)
        // journalctl exits with status 1 for a successful --grep with no matches.
        if searching, output.status == 1, lines.isEmpty,
           diagnostic.isEmpty || diagnostic.hasPrefix("Hint: You are currently not seeing messages") {
            return []
        }
        try output.checkStatus()
        guard output.stdout.count <= outputLimit else {
            throw MacTernError(message: String(localized: "The journal response is too large to display."))
        }
        return try lines.map { line in
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                throw invalidResponse
            }
            return object
        }
    }

    private static func diagnostic(_ output: CommandOutput) -> String {
        String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate static var invalidResponse: MacTernError {
        MacTernError(message: String(localized: "The host returned an invalid journal entry."))
    }

    private static let script = #"""
        export SYSTEMD_COLORS=0 SYSTEMD_URLIFY=0
        exec journalctl --no-pager --output=json "$@"
        """#
}
