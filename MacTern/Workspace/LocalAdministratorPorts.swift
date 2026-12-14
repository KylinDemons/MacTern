import Foundation

enum LocalAdministratorPorts {
    static let authorizationPurpose: LocalizedStringResource =
        "MacTern will use administrator access to read ports held by other users or protected processes."

    // Keep the elevated shell command fixed. The localized argument only supplies dialog text.
    private static let script = #"""
    on run arguments
        try
            set commandText to "set -o pipefail
    port_output=$(/usr/sbin/lsof -nP -w -iTCP -sTCP:LISTEN -iUDP -F0pcfPtnT 2>&1 | /usr/bin/base64)
    port_status=$?
    if [ \"$port_status\" -ne 0 ]; then
        if [ \"$port_status\" -eq 1 ] && [ -z \"$port_output\" ]; then exit 0; fi
        printf '%s' \"$port_output\" | /usr/bin/base64 -D >&2
        exit \"$port_status\"
    fi
    printf '%s' \"$port_output\""
            return do shell script commandText with administrator privileges with prompt (item 1 of arguments) without altering line endings
        on error errorMessage number errorNumber
            if errorNumber is -128 then return "cancelled"
            error errorMessage number errorNumber
        end try
    end run
    """#

    static func read() async throws -> [PortBinding] {
        let prompt = String(localized: authorizationPurpose)
        let result = try await CommandRunner.run("/usr/bin/osascript", arguments: ["-e", script, prompt],
                                                 timeout: 300, outputLimit: nil)
        let output = try result.checkedText().trimmingCharacters(in: .whitespacesAndNewlines)
        if output == "cancelled" { throw CancellationError() }
        try Task.checkCancellation()
        guard let data = Data(base64Encoded: output.filter { !$0.isWhitespace }) else {
            throw MacTernError(message: String(localized: "macOS returned an unreadable port list."))
        }
        return parse(data, inspectLocalSockets: true)
    }

    static func parse(_ data: Data, inspectLocalSockets: Bool = false) -> [PortBinding] {
        var ports = Set<PortBinding>()
        var pid: Int32?
        var process: String?

        // lsof ends each field with NUL and adds a newline after each process or file record.
        let records = String(decoding: data, as: UTF8.self).components(separatedBy: "\0\n")
        for record in records {
            let fields = record.split(separator: "\0")
            guard let first = fields.first else { continue }
            if first.hasPrefix("p") {
                pid = Int32(first.dropFirst())
                process = fields.first(where: { $0.hasPrefix("c") }).map { String($0.dropFirst()) }
                continue
            }
            guard first.hasPrefix("f"), let pid, pid > 0,
                  let type = fields.first(where: { $0.hasPrefix("t") }),
                  let protocolField = fields.first(where: { $0.hasPrefix("P") }),
                  let transport = PortBinding.Transport(rawValue: protocolField.dropFirst().lowercased()),
                  let endpoint = fields.first(where: { $0.hasPrefix("n") })?.dropFirst(),
                  !endpoint.contains("->"),
                  let separator = endpoint.lastIndex(of: ":"),
                  let port = UInt16(endpoint[endpoint.index(after: separator)...]), port > 0 else { continue }
            if transport == .tcp, !fields.contains("TST=LISTEN") { continue }

            let family: PortBinding.Family
            switch type {
            case "tIPv4": family = .ipv4
            case "tIPv6": family = .ipv6
            default: continue
            }
            let address = endpoint[..<separator].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            // lsof reports the socket's native family. Use libproc flags where available.
            let actualFamily: PortBinding.Family
            if inspectLocalSockets, family == .ipv6, let fd = Int32(first.dropFirst()),
               let details = LocalProcessPorts.binding(pid: pid, fd: fd, process: process),
               details.transport == transport, details.port == port, details.address == address {
                actualFamily = details.family
            } else {
                actualFamily = family
            }
            ports.insert(PortBinding(transport: transport, family: actualFamily, address: address,
                                   port: port, process: process, pid: pid))
        }
        return Array(ports)
    }
}
