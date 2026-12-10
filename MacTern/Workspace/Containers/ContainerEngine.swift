import Foundation

enum ContainerEngine: String, CaseIterable, Identifiable, Sendable {
    case docker, podman

    var id: Self { self }
    var title: String { self == .docker ? "Docker" : "Podman" }
    var hostVariable: String { self == .docker ? "DOCKER_HOST" : "CONTAINER_HOST" }

    var endpointExample: String {
        switch self {
        case .docker: "unix:///run/user/1000/docker.sock"
        case .podman: "unix:///run/user/1000/podman/podman.sock"
        }
    }

    static let macPath = #"/Applications/Docker.app/Contents/Resources/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"#

    static func detectionCommand(for platform: SSHPlatform) -> String {
        if platform == .windows {
            return SSHPlatform.powerShell(windowsEngineLookup + "\n" + #"""
                foreach ($engine in 'docker','podman') {
                    if (Find-ContainerEngine $engine) { $engine }
                }
                """#)
        }
        let path = platform == .macOS ? "export PATH=\"\(macPath)\"\n" : ""
        return "/bin/sh -c " + DockerComposeShell.quote(path + """
        for engine in docker podman; do
            if command -v "$engine" >/dev/null 2>&1; then printf '%s\\n' "$engine"; fi
        done
        """)
    }

    fileprivate static let windowsEngineLookup = #"""
        function Find-ContainerEngine($engine) {
            $command = Get-Command "$engine.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($command) { return $command.Source }
            $relative = if ($engine -eq 'docker') { 'Docker\Docker\resources\bin\docker.exe' } else { 'RedHat\Podman\podman.exe' }
            $candidate = Join-Path $env:ProgramFiles $relative
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        }
        """#
}

enum ContainerLogLines: Int, CaseIterable {
    case hundred = 100
    case threeHundred = 300
    case thousand = 1_000
    case asManyAsPossible = 0

    var byteLimit: Int? {
        guard self == .asManyAsPossible else { return nil }
        let available = MacMetricsCollector.availableMemoryBytes() ?? ProcessInfo.processInfo.physicalMemory / 8
        // Budget for decoded text and layout as well as the captured bytes.
        return Int(min(4 * 1_024 * 1_024, max(128 * 1_024, available / 512)))
    }

    func tailLines(byteLimit: Int?) -> Int {
        // Limit history requested over SSH. The byte limit handles variable-length lines.
        byteLimit.map { $0 / 128 } ?? rawValue
    }

    static func decodeTail(_ data: Data, byteLimit: Int) -> String {
        guard data.count > byteLimit, let previousByte = data.first else {
            return String(decoding: data, as: UTF8.self)
        }
        // Capture one extra byte to tell whether the retained tail starts on a line boundary.
        let tail = data.dropFirst()
        if previousByte != 10, let newline = tail.firstIndex(of: 10), newline < tail.index(before: tail.endIndex) {
            return String(decoding: tail[tail.index(after: newline)...], as: UTF8.self)
        }
        // A single oversized line can still be useful. Skip any partial UTF-8 character.
        return String(decoding: tail.drop(while: { $0 & 0xC0 == 0x80 }), as: UTF8.self)
    }
}

struct ContainerTarget: Equatable {
    let engine: ContainerEngine
    let endpoint: String
    var platform: SSHPlatform = .linux

    func command(_ arguments: [String]) -> String {
        if platform == .windows { return windowsCommand(arguments) }
        var prefix = [engine.rawValue]
        if !endpoint.isEmpty {
            switch engine {
            case .docker: prefix = ["env", "DOCKER_CONTEXT=", "DOCKER_HOST=\(endpoint)", "docker"]
            case .podman: prefix += ["--url", endpoint]
            }
        }
        let invocation = (prefix + arguments).map(DockerComposeShell.quote).joined(separator: " ")
        return platform == .macOS ? "PATH=\"\(ContainerEngine.macPath)\" " + invocation : invocation
    }

    private func windowsCommand(_ arguments: [String]) -> String {
        let arguments = (engine == .podman && !endpoint.isEmpty ? ["--url", endpoint] : []) + arguments
        let native = arguments.map(Self.windowsArgument).joined(separator: " ")
        let native64 = Data(native.utf8).base64EncodedString()
        let endpoint64 = Data(endpoint.utf8).base64EncodedString()
        return SSHPlatform.powerShell(ContainerEngine.windowsEngineLookup + "\n" + #"""
            $ErrorActionPreference = 'Stop'
            $engine = '\#(engine.rawValue)'
            $exe = Find-ContainerEngine $engine
            if (!$exe) { exit 127 }
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $exe
            $psi.UseShellExecute = $false
            $psi.Arguments = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\#(native64)'))
            if ($engine -eq 'docker' -and '\#(endpoint64)') {
                $psi.EnvironmentVariables.Remove('DOCKER_CONTEXT')
                $psi.EnvironmentVariables['DOCKER_HOST'] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\#(endpoint64)'))
            }
            $process = [Diagnostics.Process]::Start($psi)
            $process.WaitForExit()
            exit $process.ExitCode
            """#)
    }

    private static func windowsArgument(_ argument: String) -> String {
        var result = "\""
        var slashes = 0
        for character in argument {
            if character == "\\" {
                slashes += 1
                continue
            }
            result += String(repeating: "\\", count: character == "\"" ? 2 * slashes + 1 : slashes)
            result.append(character)
            slashes = 0
        }
        return result + String(repeating: "\\", count: 2 * slashes) + "\""
    }

    var versionCommand: String {
        let format = engine == .docker
            ? "{{.Server.Version}}"
            : "{{if .Server}}{{.Server.Version}}{{else}}{{.Client.Version}}{{end}}"
        return command(["version", "--format", format])
    }

    var containersCommand: String {
        inventoryCommand(["ps", "--all", "--no-trunc"],
                         fields: ["ID", "Names", "Image", "State", "Status", "Ports", "Command", "CreatedAt"])
    }

    var imagesCommand: String {
        imagesCommand(danglingOnly: false)
    }

    var networksCommand: String {
        inventoryCommand(["network", "ls", "--no-trunc"], fields: ["ID", "Name", "Driver", "Internal"])
    }

    func imagesCommand(danglingOnly: Bool) -> String {
        let filters = danglingOnly ? ["--filter", "dangling=true"] : []
        return inventoryCommand(["images", "--no-trunc"] + filters,
                                fields: ["ID", "Repository", "Tag", "Size", "CreatedAt"])
    }

    var statsCommand: String {
        inventoryCommand(["stats", "--no-stream"], fields: ["ID", "CPUPerc", "MemPerc", "NetIO"])
    }

    var diskUsageCommand: String {
        inventoryCommand(["system", "df"], fields: ["Reclaimable"])
    }

    func logsCommand(_ id: String, lines: Int, timestamps: Bool, follow: Bool = false) -> String {
        var arguments = ["logs", "--tail", String(lines)]
        if timestamps { arguments.append("--timestamps") }
        if follow { arguments.append("--follow") }
        return command(arguments + ["--", id])
    }

    func inventoryCommand(_ arguments: [String], fields: [String], operands: [String] = []) -> String {
        // Stringify the fields before JSON escaping so both CLIs return the same record shape.
        let format = "[" + fields.map { "{{json (printf \"%v\" .\($0))}}" }.joined(separator: ",") + "]"
        return command(arguments + ["--format", format] + (operands.isEmpty ? [] : ["--"] + operands))
    }
}

struct ManagedContainer: Identifiable, Equatable {
    enum State: String {
        case running, paused, restarting, created, configured, exited, stopped, dead, removing, initialized, stopping
        case unknown

        var title: LocalizedStringResource {
            switch self {
            case .running: "Running"
            case .paused: "Paused"
            case .restarting: "Restarting"
            case .created, .configured, .initialized: "Container Created"
            case .exited, .stopped, .dead: "Stopped"
            case .removing: "Removing"
            case .stopping: "Stopping"
            case .unknown: "Unknown"
            }
        }

        var canStart: Bool {
            switch self {
            case .created, .configured, .initialized, .exited, .stopped: true
            default: false
            }
        }
    }

    let id: String
    let name: String
    let image: String
    let state: State
    let status: String
    let ports: String
    let command: String
    let created: Date?

    init(_ fields: [String]) {
        id = fields[0]
        name = fields[1].isEmpty ? String(id.prefix(12)) : fields[1]
        image = fields[2]
        state = State(rawValue: fields[3].lowercased()) ?? .unknown
        status = fields[4]
        ports = fields[5]
        command = fields[6]
        created = ContainerCreationTime.parse(fields[7])
    }
}

struct ManagedImage: Identifiable {
    let imageID: String
    let repository: String
    let tag: String
    let size: String
    let created: Date?

    var id: String { reference ?? imageID }
    var shortID: String { String(imageID.split(separator: ":").last?.prefix(12) ?? "") }
    var reference: String? {
        guard !repository.isEmpty, !tag.isEmpty, repository != "<none>", tag != "<none>" else { return nil }
        return "\(repository):\(tag)"
    }

    init(_ fields: [String]) {
        imageID = fields[0]
        repository = fields[1]
        tag = fields[2]
        size = fields[3]
        created = ContainerCreationTime.parse(fields[4])
    }
}

enum ContainerCreationTime {
    static func parse(_ value: String) -> Date? {
        // Docker and Podman add a zone name after the numeric offset. The offset identifies the instant.
        let source = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = source.wholeMatch(of: #/([0-9]{4}-[0-9]{2}-[0-9]{2})[ T]([0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]{1,9})? *(Z|[+-][0-9]{2}:?[0-9]{2})(?: +\S+)?/#) else {
            return nil
        }
        let iso8601 = "\(match.1)T\(match.2)\(match.3 ?? "")\(match.4)"
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: match.3 != nil).parse(iso8601)
    }

    static func display(_ date: Date?, in timeZone: TimeZone = .autoupdatingCurrent) -> String {
        guard let date else { return "—" }
        let format = Date.ISO8601FormatStyle(dateTimeSeparator: .space, timeZone: timeZone)
            .year().month().day().time(includingFractionalSeconds: false)
        return date.formatted(format)
    }
}

struct ContainerMetrics: Equatable {
    let cpu: String
    let memory: String
    let received: String?
    let sent: String?

    init(_ fields: [String]) {
        cpu = fields[1]
        memory = fields[2]
        let network = fields[3].split(separator: "/", maxSplits: 1)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        received = network.count == 2 && network[0].first?.isNumber == true ? network[0] : nil
        sent = network.count == 2 && network[1].first?.isNumber == true ? network[1] : nil
    }
}

enum ContainerOutput {
    static func rows<Value>(_ output: String, columns: Int, map: ([String]) -> Value) throws -> [Value] {
        let decoder = JSONDecoder()
        return try output.split(whereSeparator: \.isNewline).map { line in
            guard let fields = try? decoder.decode([String].self, from: Data(line.utf8)),
                  fields.count == columns, !fields[0].isEmpty else {
                throw MacTernError(message: String(localized: "The container engine returned an unreadable response."))
            }
            return map(fields)
        }
    }

    static func reclaimableBytes(_ output: String) throws -> Int64? {
        let values = try rows(output, columns: 1) { bytes($0[0]) }
        guard !values.isEmpty, values.allSatisfy({ $0 != nil }) else { return nil }
        let total = values.compactMap { $0 }.reduce(0, +)
        return Int64(exactly: total.rounded())
    }

    private static func bytes(_ size: String) -> Double? {
        guard let match = size.prefixMatch(of: #/([0-9]+(?:\.[0-9]+)?)\s*([A-Za-z]+)(?:\s|$)/#),
              let value = Double(match.1) else { return nil }
        let unit = match.2.lowercased()
        if unit == "b" { return value }
        guard let power = ["k", "m", "g", "t", "p", "e"].firstIndex(where: { unit == $0 + "b" || unit == $0 + "ib" })
        else { return nil }
        return value * pow(unit.hasSuffix("ib") ? 1024 : 1000, Double(power + 1))
    }
}
