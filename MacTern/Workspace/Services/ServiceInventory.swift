import Foundation

enum ServiceScope: String, CaseIterable, Identifiable, Sendable {
    case system, user

    var id: Self { self }
    var title: LocalizedStringResource {
        switch self {
        case .system: "System"
        case .user: LocalizedStringResource("service.scope.user", defaultValue: "User")
        }
    }
}

enum ServiceState: String, Sendable {
    case active, inactive, failed, activating, deactivating, reloading, refreshing, maintenance, unknown

    var title: LocalizedStringResource {
        switch self {
        case .active: "Active"
        case .inactive: "Inactive"
        case .failed: "Failed"
        case .activating: "Starting"
        case .deactivating: "Stopping"
        case .reloading: "Reloading"
        case .refreshing: "Refreshing"
        case .maintenance: "Maintenance"
        case .unknown: "Unknown"
        }
    }

    var needsAttention: Bool {
        switch self {
        case .failed, .activating, .deactivating, .maintenance: true
        default: false
        }
    }
}

enum ServiceAction: String, Sendable {
    case start, stop, restart, enable, disable

    var title: LocalizedStringResource {
        switch self {
        case .start: "Start"
        case .stop: "Stop"
        case .restart: "Restart"
        case .enable: "Enable at Startup"
        case .disable: "Disable at Startup"
        }
    }

    var symbol: String {
        switch self {
        case .start: "play"
        case .stop: "stop"
        case .restart: "arrow.clockwise"
        case .enable: "checkmark.circle"
        case .disable: "nosign"
        }
    }

    var needsConfirmation: Bool { self == .stop || self == .restart || self == .disable }
}

struct ServiceUnit: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let scope: ServiceScope
        let name: String

        var type: String { name.split(separator: ".").last.map(String.init) ?? "" }
    }

    let id: ID
    var description = ""
    var loadState = ""
    var state: ServiceState = .unknown
    var substate = ""
    var startup = ""
    var result = ""
    var exitStatus: Int?
    var memory: Int64?
    var stateSince: Date?
    var sampledAt: Date?
    var canStart = true
    var canStop = true

    var name: String { id.name }
    var isDisabled: Bool { startup == "disabled" }

    var elapsed: Duration? {
        guard let sampledAt, let stateSince else { return nil }
        return .seconds(max(0, sampledAt.timeIntervalSince(stateSince)))
    }

    var runtimeActions: [ServiceAction] {
        guard !name.hasSuffix("@.\(id.type)"), loadState != "not-found", loadState != "error",
              loadState != "bad-setting", startup != "alias" else { return [] }
        let start = canStart && loadState != "masked" && !startup.hasPrefix("masked")
        switch state {
        case .active, .reloading, .refreshing:
            return (canStop ? [.stop] : []) + (start && canStop ? [.restart] : [])
        case .activating:
            return canStop ? [.stop] : []
        case .inactive, .failed:
            return start ? [state == .failed && canStop ? .restart : .start] : []
        case .deactivating, .maintenance, .unknown:
            return []
        }
    }

    var startupAction: ServiceAction? {
        switch startup {
        case "disabled": .enable
        case "enabled": .disable
        default: nil
        }
    }
}

enum ServiceDocument: String, Sendable {
    case status, unitFile

    var title: LocalizedStringResource {
        switch self {
        case .status: "Status"
        case .unitFile: "Unit File"
        }
    }

    var symbol: String {
        switch self {
        case .status: "info.circle"
        case .unitFile: "doc.text"
        }
    }
}

struct ServiceInventory: Sendable {
    let units: [ServiceUnit]
    let userScopeIssue: String?
}

struct ServiceJournalPage: Sendable {
    let text: String
    let notice: String
    let olderThan: String?
}

struct ServiceManager: Sendable {
    let shell: SSHRemoteShell

    func inventory() async throws -> ServiceInventory {
        async let systemUnits = units(in: .system)
        async let userSnapshot: (units: [ServiceUnit], issue: String?) = {
            do {
                return (try await units(in: .user), nil)
            } catch {
                return ([], error.localizedDescription)
            }
        }()
        let (system, user) = try await (systemUnits, userSnapshot)
        try Task.checkCancellation()
        let sorted = (system + user.units).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame
                ? $0.id.scope.rawValue < $1.id.scope.rawValue
                : order == .orderedAscending
        }
        return ServiceInventory(units: sorted, userScopeIssue: user.issue)
    }

    func document(_ document: ServiceDocument, for id: ServiceUnit.ID) async throws -> String {
        let verb = document == .status ? "status" : "cat"
        let result = try await shell.run(Self.scopeEnvironment + "\n" + #"exec systemctl --"$1" --no-pager --full "$2" -- "$3""#,
                                         [id.scope.rawValue, verb, id.name])
        // systemctl status uses LSB status codes for inactive and missing units.
        if document == .status, (1...4).contains(result.status), !result.stdout.isEmpty {
            return [result.stdout, result.stderr].map { String(decoding: $0, as: UTF8.self) }
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return try result.checkedText()
    }

    func journalPreview(for id: ServiceUnit.ID) async throws -> String {
        let output = try await readJournal(for: id, arguments: ["--lines=5", "--output=short-iso"], byteLimit: 262_144)
        let text = try output.checkedText().trimmingCharacters(in: .whitespacesAndNewlines)
        let notice = String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return [notice, text == "-- No entries --" ? "" : text].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func journalPage(for id: ServiceUnit.ID, lines: Int, timestamps: Bool, before cursor: String?) async throws -> ServiceJournalPage {
        let byteLimit = 4_194_304
        var arguments = ["--reverse", "--show-cursor", "--lines=\(lines)", timestamps ? "--output=short-iso" : "--output=cat"]
        if let cursor { arguments.append("--after-cursor=\(cursor)") }
        let output = try await readJournal(for: id, arguments: arguments, byteLimit: byteLimit + 1)
        let notice = String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        var text = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        // With no matching entries, --show-cursor can exit 1 because there is no cursor to print.
        if output.status == 1, text == "-- No entries --" || (text.isEmpty && notice.isEmpty) {
            return ServiceJournalPage(text: "", notice: notice, olderThan: nil)
        }
        try output.checkStatus()
        guard output.stdout.count <= byteLimit else {
            throw MacTernError(message: String(localized: "This log page is too large. Select fewer entries and try again."))
        }

        var olderThan: String?
        // In reverse order the final cursor points to the oldest entry in this page.
        if let marker = text.range(of: "\n-- cursor: ", options: .backwards) {
            let cursorLine = text[marker.upperBound...]
            if !cursorLine.isEmpty && !cursorLine.contains(where: \.isNewline) {
                olderThan = String(cursorLine)
                text.removeSubrange(marker.lowerBound...)
            }
        }
        if text == "-- No entries --" {
            text = ""
            olderThan = nil
        }
        if olderThan == cursor { olderThan = nil }
        return ServiceJournalPage(text: text, notice: notice, olderThan: olderThan)
    }

    func perform(_ action: ServiceAction, on id: ServiceUnit.ID) async throws {
        let arguments = [id.scope.rawValue, action.rawValue, id.name]
        let result = try await shell.run(Self.actionScript, arguments, timeout: 90)
        let diagnostic = String(decoding: result.stderr, as: UTF8.self)
        guard result.status != 0, id.scope == .system,
              diagnostic.contains("Interactive authentication required") || diagnostic.contains("Access denied")
                || diagnostic.contains("Permission denied") else {
            _ = try result.checkedText()
            return
        }

        try Task.checkCancellation()
        if let passwordID = shell.host.sudoPasswordID {
            var administrator = shell
            administrator.administrator = .password(passwordID)
            _ = try await administrator.run(Self.actionScript, arguments, timeout: 90).checkedText()
        } else {
            let noninteractive = #"exec sudo -n -- systemctl --system --no-pager --no-ask-password "$2" -- "$3""#
            _ = try await shell.run(noninteractive, arguments, timeout: 90).checkedText()
        }
    }

    private func readJournal(for id: ServiceUnit.ID, arguments: [String], byteLimit: Int) async throws -> CommandOutput {
        let option = id.scope == .user ? "--user-unit" : "--unit"
        let output = try await shell.run(Self.journalScript, ["\(option)=\(id.name)"] + arguments,
                                         timeout: 30, outputLimit: byteLimit)
        if output.status == 127 {
            throw MacTernError(message: String(localized: "journalctl is unavailable on this host."))
        }
        return output
    }

    private func units(in scope: ServiceScope) async throws -> [ServiceUnit] {
        let output = try await shell.run(Self.inventoryScript, [scope.rawValue], timeout: 25, outputLimit: 4_194_304)
        if output.status == 64 {
            throw MacTernError(message: String(localized: "systemctl is unavailable on this host."))
        }
        return try Self.parseInventory(try output.checkedText(), scope: scope)
    }

    private static let scopeEnvironment = #"""
        if [ "$1" = user ] && [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
            runtime=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
            if [ -S "$runtime/bus" ]; then
                export XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus"
            fi
        fi
        export SYSTEMD_COLORS=0 SYSTEMD_URLIFY=0
        """#

    private static let actionScript = scopeEnvironment + "\n"
        + #"exec systemctl --"$1" --no-pager --no-ask-password "$2" -- "$3""#

    private static let journalScript = #"""
        export SYSTEMD_COLORS=0 SYSTEMD_URLIFY=0
        exec journalctl --no-pager "$@"
        """#

    private static let inventoryScript = scopeEnvironment + "\n" + #"""
        command -v systemctl >/dev/null 2>&1 || exit 64
        export TZ=UTC
        systemctl --"$1" list-units --all --no-legend --no-pager --plain --full --type=service,socket,mount,timer || exit $?
        printf '\n@@MACTERN_UNIT_FILES@@\n'
        systemctl --"$1" list-unit-files --no-legend --no-pager --full --type=service,socket,mount,timer || exit $?
        printf '\n@@MACTERN_UNIT_PROPERTIES@@\n'
        date +%s
        systemctl --"$1" show --all --no-pager \
            --property=Id,SubState,UnitFileState,Result,ExecMainStatus,MemoryCurrent,CanStart,CanStop,RefuseManualStart,RefuseManualStop,ActiveEnterTimestamp,ActiveExitTimestamp,InactiveEnterTimestamp,InactiveExitTimestamp,StateChangeTimestamp \
            -- '*.service' '*.socket' '*.mount' '*.timer'
        printf '\n@@MACTERN_UNIT_END@@'
        """#

    static func parseInventory(_ output: String, scope: ServiceScope) throws -> [ServiceUnit] {
        let sections = output.components(separatedBy: "\n@@MACTERN_UNIT_")
        guard sections.count == 4, sections[1].hasPrefix("FILES@@\n"),
              sections[2].hasPrefix("PROPERTIES@@\n"), sections[3] == "END@@" else {
            throw MacTernError(message: String(localized: "The systemd unit list was incomplete."))
        }

        var units: [ServiceUnit.ID: ServiceUnit] = [:]
        for line in sections[0].split(whereSeparator: \.isNewline) {
            var fields = line.split(maxSplits: 4, whereSeparator: \.isWhitespace)
            if fields.first == "●" {
                fields = line.drop(while: \.isWhitespace).dropFirst()
                    .split(maxSplits: 4, whereSeparator: \.isWhitespace)
            }
            guard fields.count >= 4, let id = unitID(fields[0], scope: scope) else { continue }
            var unit = ServiceUnit(id: id)
            unit.loadState = String(fields[1])
            unit.state = ServiceState(rawValue: String(fields[2])) ?? .unknown
            unit.substate = String(fields[3])
            if fields.count == 5 { unit.description = fields[4].trimmingCharacters(in: .whitespaces) }
            units[id] = unit
        }

        for line in sections[1].dropFirst("FILES@@\n".count).split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, let id = unitID(fields[0], scope: scope) else { continue }
            var unit = units[id] ?? ServiceUnit(id: id, state: fields[1] == "alias" ? .unknown : .inactive)
            unit.startup = String(fields[1])
            units[id] = unit
        }

        let details = sections[2].dropFirst("PROPERTIES@@\n".count)
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let sampledAt = details.first.flatMap { TimeInterval($0) }.map(Date.init(timeIntervalSince1970:))
        if details.count == 2 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE yyyy-MM-dd HH:mm:ss 'UTC'"
            for block in details[1].components(separatedBy: "\n\n") {
                let lines: [Substring] = block.split(whereSeparator: \.isNewline)
                let fields = lines.reduce(into: [String: String]()) { values, line in
                    let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    if pair.count == 2 { values[String(pair[0])] = String(pair[1]) }
                }
                guard let name = fields["Id"], let id = unitID(name[...], scope: scope),
                      var unit = units[id] else { continue }
                if let startup = fields["UnitFileState"], !startup.isEmpty { unit.startup = startup }
                if let substate = fields["SubState"], !substate.isEmpty { unit.substate = substate }
                unit.result = fields["Result"] ?? ""
                unit.exitStatus = fields["ExecMainStatus"].flatMap(Int.init)
                unit.memory = fields["MemoryCurrent"].flatMap(Int64.init).flatMap { $0 >= 0 ? $0 : nil }
                unit.canStart = fields["CanStart"] != "no" && fields["RefuseManualStart"] != "yes"
                unit.canStop = fields["CanStop"] != "no" && fields["RefuseManualStop"] != "yes"
                unit.sampledAt = sampledAt
                let timestamp: String
                switch unit.state {
                case .active, .reloading, .refreshing: timestamp = "ActiveEnterTimestamp"
                case .activating: timestamp = "InactiveExitTimestamp"
                case .deactivating: timestamp = "ActiveExitTimestamp"
                case .inactive, .failed: timestamp = "InactiveEnterTimestamp"
                case .maintenance, .unknown: timestamp = "StateChangeTimestamp"
                }
                unit.stateSince = fields[timestamp].flatMap(formatter.date(from:))
                    ?? fields["StateChangeTimestamp"].flatMap(formatter.date(from:))
                units[id] = unit
            }
        }
        return Array(units.values)
    }

    private static func unitID(_ name: Substring, scope: ServiceScope) -> ServiceUnit.ID? {
        guard !name.contains(where: { "*?[]/".contains($0) }),
              let type = name.split(separator: ".", omittingEmptySubsequences: false).last,
              ["service", "socket", "mount", "timer"].contains(String(type)) else { return nil }
        return ServiceUnit.ID(scope: scope, name: String(name))
    }
}
