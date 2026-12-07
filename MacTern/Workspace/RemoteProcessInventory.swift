import Foundation

struct RemoteProcess: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let pid: Int32
        let started: String?
        let startTicks: UInt64?
    }

    let id: ID
    let parentPID: Int32
    let user: String
    let name: String
    let state: String
    let isKernelThread: Bool
    var cpu: Double?
    var memoryShare: Double?
    var residentMemory: Int64?
    var virtualMemory: Int64?
    var threads: Int32?
    var priority: Int32?
    var nice: Int32?
    var terminal: String?
    var elapsed: String?
    var cpuTime: String?

    var pid: Int32 { id.pid }

    var stateName: LocalizedStringResource? {
        switch state.first {
        case "R": "Running"
        case "S": "Sleeping"
        case "D": "Uninterruptible Sleep"
        case "T": "Stopped"
        case "t": "Tracing Stop"
        case "Z": "Zombie"
        case "I": "Idle"
        case "X", "x": "Dead"
        case "P": "Parked"
        default: nil
        }
    }
}

enum RemoteProcessSignal: String, Sendable {
    case stop = "TERM"
    case forceEnd = "KILL"

    var title: LocalizedStringResource {
        switch self {
        case .stop: "Stop (SIGTERM)"
        case .forceEnd: "Force End (SIGKILL)"
        }
    }
}

enum RemoteProcessInventory {
    private static let kernelThreadFlag: UInt32 = 0x00200000 // Linux PF_KTHREAD

    private enum Format: String {
        case procps, portable, busybox

        var fieldCount: Int {
            switch self {
            case .procps: 20
            case .portable: 19
            case .busybox: 6
            }
        }
    }

    static let snapshotCommand = #"""
    export LC_ALL=C.UTF-8
    collect() {
        format=$1
        shift
        sh -c 'printf "mactern-processes %s %s %s\n" "$1" "$2" "$$"; shift 2; exec ps "$@"' sh "$format" "$$" "$@"
    }
    if { [ -r /proc/self/stat ] &&
         snapshot=$(collect procps -ww -e -o pid= -o ppid= -o user:32= -o pcpu= -o pmem= -o rss= -o vsz= -o stat= -o pri= -o nice= -o tty= -o etime= -o time= -o lstart= -o nlwp= -o comm= 2>/dev/null); } ||
       snapshot=$(collect portable -ww -A -o pid= -o ppid= -o user= -o pcpu= -o pmem= -o rss= -o vsz= -o stat= -o pri= -o nice= -o tty= -o etime= -o time= -o lstart= -o comm= 2>/dev/null) ||
       snapshot=$(collect busybox -o pid= -o ppid= -o user= -o stat= -o vsz= -o comm=); then
        if [ -r /proc/self/stat ] && command -v awk >/dev/null 2>&1; then
            printf '%s\n' "$snapshot" | awk '
                $1 ~ /^[1-9][0-9]*$/ {
                    path = "/proc/" $1 "/stat"
                    record = ""
                    while ((getline line < path) > 0) record = line
                    close(path)
                    if (sub(/^.*\) /, "", record)) {
                        split(record, fields, " ")
                        if (fields[20] ~ /^[0-9]+$/ && fields[7] ~ /^[0-9]+$/)
                            printf "@%s:%s\t", fields[20], fields[7]
                    }
                }
                { print }
            ' || exit 64
        else
            printf '%s\n' "$snapshot"
        fi
        printf 'mactern-processes-end\n'
    else
        exit 64
    fi
    """#

    static func read(using shell: SSHRemoteShell) async throws -> [RemoteProcess] {
        let result = try await shell.run(snapshotCommand, [], outputLimit: 8 * 1_048_576)
        try Task.checkCancellation()
        if result.status == 64 {
            let diagnostic = MacTernError(message: String(decoding: result.stderr, as: UTF8.self))
            if RemoteFileFailure.isPermissionDenied(diagnostic) { _ = try result.checkedText() }
            throw MacTernError(message: String(localized: "The host’s ps command could not list processes."))
        }
        return try decode(result.checkedText())
    }

    static func decode(_ output: String) throws -> [RemoteProcess] {
        // The last header identifies the format that succeeded and the PIDs used to collect it.
        let lines = output.split(whereSeparator: \.isNewline)
        guard let end = lines.lastIndex(of: "mactern-processes-end"),
              let header = lines[..<end].lastIndex(where: { $0.hasPrefix("mactern-processes ") }) else {
            throw MacTernError(message: String(localized: "The host returned an incomplete process list."))
        }
        let metadata = lines[header].split(separator: " ")
        guard metadata.count == 4, let format = Format(rawValue: String(metadata[1])),
              let shell = Int32(metadata[2]), let collector = Int32(metadata[3]) else {
            throw MacTernError(message: String(localized: "The host returned an incomplete process list."))
        }
        var seen: Set<Int32> = [shell, collector]
        return lines[(header + 1)..<end].compactMap { line in
            guard let process = decodeRow(line, format: format), seen.insert(process.pid).inserted else { return nil }
            return process
        }
    }

    private static func decodeRow(_ line: Substring, format: Format) -> RemoteProcess? {
        let parts = line.first == "@" ? line.dropFirst().split(separator: "\t", maxSplits: 1) : []
        let row = parts.count == 2 ? parts[1] : line
        let metadata = parts.count == 2 ? parts[0].split(separator: ":", maxSplits: 1) : []
        let startTicks = metadata.first.flatMap { UInt64($0) }
        let flags = metadata.count == 2 ? UInt32(metadata[1]) : nil
        let isKernelThread = flags.map { $0 & kernelThreadFlag != 0 } ?? false
        let fields = row.split(maxSplits: format.fieldCount - 1, whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count >= format.fieldCount - 1, let pid = Int32(fields[0]), pid > 0,
              let parent = Int32(fields[1]), parent >= 0 else { return nil }
        let command = fields.count == format.fieldCount ? fields[format.fieldCount - 1].trimmingCharacters(in: .whitespaces) : ""
        let name = switch format {
        case .portable where command.hasPrefix("/"): (command as NSString).lastPathComponent
        default: command.isEmpty ? "—" : command
        }
        let started = format == .busybox ? nil : fields[13...17].joined(separator: " ")
        var process = RemoteProcess(id: .init(pid: pid, started: started, startTicks: startTicks), parentPID: parent, user: String(fields[2]),
                                    name: name, state: String(fields[format == .busybox ? 3 : 7]), isKernelThread: isKernelThread)
        if format == .busybox {
            process.virtualMemory = busyBoxMemory(fields[4])
            return process
        }
        process.cpu = percentage(fields[3])
        process.memoryShare = percentage(fields[4])
        process.residentMemory = bytes(fields[5], multiplier: 1024)
        process.virtualMemory = bytes(fields[6], multiplier: 1024)
        process.priority = Int32(fields[8])
        process.nice = Int32(fields[9])
        if fields[10] != "?" && fields[10] != "??" && fields[10] != "-" { process.terminal = String(fields[10]) }
        process.elapsed = String(fields[11])
        process.cpuTime = String(fields[12])
        if format == .procps { process.threads = Int32(fields[18]) }
        return process
    }

    private static func percentage(_ field: Substring) -> Double? {
        guard let number = Double(field), number.isFinite, number >= 0 else { return nil }
        return number / 100
    }

    private static func bytes(_ field: Substring, multiplier: Int64) -> Int64? {
        guard let number = Int64(field), number >= 0 else { return nil }
        let result = number.multipliedReportingOverflow(by: multiplier)
        return result.overflow ? nil : result.partialValue
    }

    private static func busyBoxMemory(_ field: Substring) -> Int64? {
        switch field.last {
        case "k", "K": bytes(field.dropLast(), multiplier: 1024)
        case "m", "M": bytes(field.dropLast(), multiplier: 1024 * 1024)
        case "g", "G": bytes(field.dropLast(), multiplier: 1024 * 1024 * 1024)
        default: bytes(field, multiplier: 1024)
        }
    }

    static func commandLine(for id: RemoteProcess.ID, using shell: SSHRemoteShell) async throws -> String? {
        guard let started = id.started else { return nil }
        let result = try await shell.run(#"LC_ALL=C.UTF-8 ps -ww -p "$1" -o lstart= -o command="#, [String(id.pid)])
        try Task.checkCancellation()
        let output = try result.checkedText()
        let fields = output.split(maxSplits: 5, whereSeparator: \.isWhitespace)
        guard fields.count == 6, fields.prefix(5).joined(separator: " ") == started else { return nil }
        return fields[5].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let signalCommand = #"""
    check_linux_task() {
        record=$(cat "/proc/$1/stat") || return 70
        fields=${record##*) }
        expected=$2
        set -f
        set -- $fields
        flags=${7-}
        case "$flags" in ''|*[!0-9]*) return 71;; esac
        [ -z "$expected" ] || [ "${20-}" = "$expected" ] || return 70
        [ "$((flags & \#(kernelThreadFlag)))" -eq 0 ] || return 72
    }

    # Confirm the identity immediately before sending a signal to the numeric PID.
    if [ -z "$2" ]; then
        [ -n "$3" ] || exit 71
        started=$(LC_ALL=C.UTF-8 ps -p "$1" -o lstart=) || exit 70
        set -f
        [ "$(printf '%s ' $started)" = "$3 " ] || exit 70
    fi
    if [ -n "$2" ] || [ -r /proc/self/stat ] || [ "$(uname -s)" = Linux ]; then
        check_linux_task "$1" "$2" || exit "$?"
    fi
    kill -s "$4" "$1"
    """#

    static func send(_ signal: RemoteProcessSignal, to id: RemoteProcess.ID, using shell: SSHRemoteShell) async throws {
        guard id.pid > 0 else { return }
        let result = try await shell.run(signalCommand, [String(id.pid), id.startTicks.map(String.init) ?? "",
                                                       id.started ?? "", signal.rawValue], outputLimit: 16_384)
        try Task.checkCancellation()
        if result.status == 71 {
            throw MacTernError(message: String(localized: "Couldn’t verify the process identity. Refresh the list and try again."))
        }
        if result.status == 72 {
            throw MacTernError(message: String(localized: "Kernel threads can only be inspected."))
        }
        let detail = String(decoding: result.stderr, as: UTF8.self).lowercased()
        let diagnostic = MacTernError(message: detail)
        if (result.status == 70 && !RemoteFileFailure.isPermissionDenied(diagnostic)) || detail.contains("no such process") {
            throw MacTernError(message: String(localized: "This process has already exited."))
        }
        _ = try result.checkedText()
    }
}
