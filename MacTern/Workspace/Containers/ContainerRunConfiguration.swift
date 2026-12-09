import Darwin
import Foundation

struct ContainerRunConfiguration {
    enum PullPolicy: String, CaseIterable {
        case missing, always, never

        var title: LocalizedStringResource {
            switch self {
            case .missing: "Pull If Missing"
            case .always: "Always Pull"
            case .never: "Use Local Image Only"
            }
        }
    }

    enum RestartPolicy: String, CaseIterable {
        case no
        case onFailure = "on-failure"
        case always
        case unlessStopped = "unless-stopped"

        var title: LocalizedStringResource {
            switch self {
            case .no: "Do Not Restart"
            case .onFailure: "On Failure"
            case .always: "Always"
            case .unlessStopped: "Unless Stopped"
            }
        }
    }

    struct Port: Identifiable {
        enum Transport: String, CaseIterable { case tcp, udp, sctp }

        let id = UUID()
        var hostAddress = ""
        var hostPort = ""
        var containerPort = ""
        var transport = Transport.tcp

        func argument() throws -> String {
            let host = hostPort.trimmed
            let source = Self.number(host)
            guard let destination = Self.number(containerPort.trimmed), host.isEmpty || source != nil else {
                throw Invalid("Enter ports from 1 to 65535. Leave the host port blank for automatic assignment.")
            }
            let port = source.map(String.init) ?? ""
            let address = hostAddress.trimmed
            let suffix = "\(destination)/\(transport.rawValue)"
            if address.isEmpty { return port.isEmpty ? suffix : "\(port):\(suffix)" }
            var ipv4 = in_addr()
            if inet_pton(AF_INET, address, &ipv4) == 1 { return "\(address):\(port):\(suffix)" }
            var ipv6 = in6_addr()
            if inet_pton(AF_INET6, address, &ipv6) == 1 { return "[\(address)]:\(port):\(suffix)" }
            throw Invalid("Enter a valid IPv4 or IPv6 address to bind a host port.")
        }

        private static func number(_ value: String) -> UInt16? {
            guard let port = UInt16(value), port != 0, value.utf8.allSatisfy({ (48...57).contains($0) }) else {
                return nil
            }
            return port
        }
    }

    struct Mount: Identifiable {
        enum Kind: String, CaseIterable {
            case volume, bind

            var title: LocalizedStringResource {
                switch self {
                case .volume: "Named Volume"
                case .bind: "Host Path"
                }
            }
        }

        let id = UUID()
        var kind = Kind.volume
        var source = ""
        var destination = ""
        var readOnly = false

        func argument() throws -> String {
            let source = kind == .volume ? source.trimmed : source
            guard destination.hasPrefix("/"), source.isMountOperand, destination.isMountOperand,
                  kind == .bind ? source.hasPrefix("/") : source.isEngineName else {
                throw Invalid("Enter a volume name or absolute host path and an absolute container path. Mount fields cannot contain commas or double quotes.")
            }
            let specification = "type=\(kind.rawValue),source=\(source),target=\(destination)"
            return readOnly ? specification + ",readonly=true" : specification
        }
    }

    struct KeyValue: Identifiable {
        let id = UUID()
        var name = ""
        var value = ""
    }

    struct Invalid: LocalizedError {
        let message: LocalizedStringResource

        init(_ message: LocalizedStringResource) { self.message = message }

        var errorDescription: String? { String(localized: message) }
    }

    var image: String
    var name = ""
    var pullPolicy = PullPolicy.missing
    var restartPolicy = RestartPolicy.no
    var removeOnExit = false
    var network = ""
    var hostname = ""
    var publishAll = false
    var ports: [Port] = []
    var mounts: [Mount] = []
    var environment: [KeyValue] = []
    var labels: [KeyValue] = []
    var entrypoint = ""
    var command = ""
    var workingDirectory = ""
    var user = ""
    var cpus = ""
    var memoryMiB = ""
    var readOnly = false
    var useInit = false
    var allGPUs = false
    var options = ""

    // A small set of portable fields; CLI options still cover engine-specific settings.
    func arguments(for engine: ContainerEngine) throws -> [String] {
        let image = image.trimmed
        let name = name.trimmed
        let network = network.trimmed
        let hostname = hostname.trimmed
        guard !image.isEmpty, !image.contains(where: \.isWhitespace), !image.hasNUL else {
            throw Invalid("Enter a valid image reference.")
        }
        guard name.isEmpty || name.isEngineName else { throw Invalid("Enter a valid container name.") }
        guard !removeOnExit || restartPolicy == .no else {
            throw Invalid("Choose either automatic removal or an automatic restart policy.")
        }
        guard ![network, hostname, entrypoint, workingDirectory, user].contains(where: \.hasNUL) else {
            throw Invalid("Remove invalid characters from the configuration.")
        }
        if (publishAll || !ports.isEmpty), ["host", "none"].contains(network) || network.hasPrefix("container:") {
            throw Invalid("This network mode cannot use published ports.")
        }
        let extra = try Self.shellArguments(options)
        guard !extra.contains("--") else { throw Invalid("Run options must appear before the image.") }
        let command = try Self.shellArguments(command)
        var arguments = ["run"] + extra + ["--detach"]
        Self.append(name, as: "--name", to: &arguments)
        if pullPolicy != .missing { arguments += ["--pull", pullPolicy.rawValue] }
        if restartPolicy != .no { arguments += ["--restart", restartPolicy.rawValue] }
        if removeOnExit { arguments.append("--rm") }
        Self.append(network, as: "--network", to: &arguments)
        Self.append(hostname, as: "--hostname", to: &arguments)
        if publishAll { arguments.append("--publish-all") }
        for port in ports { arguments += ["--publish", try port.argument()] }
        var destinations: Set<String> = []
        for mount in mounts {
            let argument = try mount.argument()
            guard destinations.insert(mount.destination).inserted else {
                throw Invalid("Use each container mount path only once.")
            }
            arguments += ["--mount", argument]
        }
        for row in environment {
            let key = row.name.trimmed
            guard key.wholeMatch(of: #/[a-zA-Z_][a-zA-Z_0-9]*/#) != nil, !row.value.hasNUL else {
                throw Invalid("Enter a valid name for each environment variable.")
            }
            arguments += ["--env", "\(key)=\(row.value)"]
        }
        for row in labels {
            let key = row.name.trimmed
            guard !key.isEmpty, !key.contains(where: { $0.isWhitespace || $0 == "=" }),
                  !key.hasNUL, !row.value.hasNUL else {
                throw Invalid("Enter a valid name for each label.")
            }
            arguments += ["--label", "\(key)=\(row.value)"]
        }
        Self.append(entrypoint, as: "--entrypoint", to: &arguments)
        Self.append(workingDirectory.trimmed, as: "--workdir", to: &arguments)
        Self.append(user.trimmed, as: "--user", to: &arguments)
        let cpus = cpus.trimmed.replacingOccurrences(of: ",", with: ".")
        if !cpus.isEmpty {
            guard cpus.wholeMatch(of: #/[0-9]+(?:\.[0-9]+)?|\.[0-9]+/#) != nil,
                  let value = Double(cpus), value.isFinite, value > 0 else {
                throw Invalid("Enter a positive number for the CPU limit.")
            }
            arguments += ["--cpus", cpus]
        }
        if !memoryMiB.trimmed.isEmpty {
            guard let memory = Int64(memoryMiB.trimmed), memory > 0, memory <= Int64.max / 1_048_576 else {
                throw Invalid("Enter a positive whole number for the memory limit.")
            }
            arguments += ["--memory", "\(memory)m"]
        }
        if readOnly { arguments.append("--read-only") }
        if useInit { arguments.append("--init") }
        if allGPUs {
            arguments += engine == .docker ? ["--gpus", "all"] : ["--device", "nvidia.com/gpu=all"]
        }
        return arguments + ["--", image] + command
    }

    private static func shellArguments(_ input: String) throws -> [String] {
        guard !input.hasNUL, let arguments = try? DockerComposeShell.arguments(in: input) else {
            throw Invalid("Check the quoting in the startup command or additional options.")
        }
        return arguments
    }

    private static func append(_ value: String, as option: String, to arguments: inout [String]) {
        if !value.isEmpty { arguments += [option, value] }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasNUL: Bool { utf8.contains(0) }
    var isEngineName: Bool { wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil }
    var isMountOperand: Bool {
        rangeOfCharacter(from: .controlCharacters) == nil && !contains(",") && !contains("\"")
    }
}
