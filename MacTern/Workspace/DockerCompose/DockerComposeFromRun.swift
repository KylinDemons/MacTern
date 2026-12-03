import Foundation
import Yams

extension DockerComposeConversion {
    static func compose(from input: String, merging existing: String = "", indent: Int = 2) throws -> DockerComposeResult {
        let commands = try DockerComposeShell.commands(in: input)
        guard !commands.isEmpty else { throw DockerComposeError.expectedRun(1) }

        var root: Node = [:]
        if !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            root = try document(existing)
            if root["services"] == nil {
                let legacy = try serviceMap(root)
                if !legacy.isEmpty {
                    for (key, _) in legacy { root.remove(key) }
                    root["services"] = .mapping(legacy)
                }
            }
            root.remove("version")
            for key in ["services", "networks", "volumes"] {
                if let node = root[key], node.mapping == nil && node.null == nil {
                    throw DockerComposeError.invalidMapping(key)
                }
            }
        }

        var services = root["services"].flatMap { $0.mapping.map(Node.mapping) } ?? [:]
        var volumes = root["volumes"].flatMap { $0.mapping.map(Node.mapping) } ?? [:]
        var networks = root["networks"].flatMap { $0.mapping.map(Node.mapping) } ?? [:]
        var serviceKeys = Set(services.entries.map(\.0))
        var containerNames = Set(services.entries.compactMap { $0.1["container_name"]?.text })
        var warnings: [String] = []
        for (index, words) in commands.enumerated() {
            var run = try RunCommand(words, number: index + 1)
            if let name = run.last("name"), !containerNames.insert(name).inserted {
                throw DockerComposeError.duplicateContainerName(name)
            }
            let base = serviceKey(run.last("name") ?? run.image)
            var key = base
            var suffix = 2
            while !serviceKeys.insert(key).inserted {
                key = "\(base)-\(suffix)"
                suffix += 1
            }
            let service = try run.service(key, networks: &networks, volumes: &volumes)
            services.define(service, forKey: key)
            warnings += run.warnings
        }
        root["services"] = services
        if !networks.entries.isEmpty { root["networks"] = networks }
        if !volumes.entries.isEmpty { root["volumes"] = volumes }
        return DockerComposeResult(
            text: try Yams.serialize(node: root, indent: indent == 4 ? 4 : 2, width: -1, allowUnicode: true),
            warnings: warnings
        )
    }

    private static func serviceKey(_ source: String) -> String {
        let component = source.split(separator: "/").last.map(String.init) ?? source
        let name = component.prefix { $0 != ":" && $0 != "@" }
        let characters = String(name.map { char in
            char.isASCII && (char.isLetter || char.isNumber || "._-".contains(char)) ? char : "-"
        })
        let cleaned = characters.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return cleaned.isEmpty ? "service" : cleaned.lowercased()
    }
}

private struct RunCommand {
    typealias Conversion = DockerComposeConversion
    let image: String
    let arguments: [String]
    let options: [(flag: String, value: String)]
    var warnings: [String] = []

    private static let extraBooleans: Set<String> = ["detach", "rm", "publish-all", "quiet", "sig-proxy", "help", "no-trunc"]
    private static let extraValues: Set<String> = [
        "network", "network-alias", "ip", "ip6", "link-local-ip", "mac-address", "mount", "volume", "volume-driver",
        "entrypoint", "health-cmd", "env-file", "stop-timeout", "ulimit", "gpus",
        "attach", "detach-keys", "cidfile", "pull", "cpu-rt-period", "cpu-rt-runtime", "cpuset-mems",
        "credential-spec", "io-maxbandwidth", "io-maxiops", "umask",
    ]
    private static let aliases = Dictionary(uniqueKeysWithValues:
        Conversion.fields.compactMap { field in field.short.map { ($0, field.flag) } } +
        [("d", "detach"), ("P", "publish-all"), ("v", "volume"), ("a", "attach"), ("q", "quiet")]
    )
    private static let booleans = extraBooleans.union(Conversion.fields.filter { $0.kind == .boolean }.map(\.flag))
    private static let values = extraValues.union(Conversion.fields.filter { $0.kind != .boolean }.map(\.flag))
        .union(Conversion.blockIOFields.map { $0.0 })

    init(_ words: [String], number: Int) throws {
        var remaining = words[...]
        if remaining.first == "$" { remaining = remaining.dropFirst() }
        if remaining.first == "sudo" { remaining = remaining.dropFirst() }
        guard remaining.popFirst() == "docker" else { throw DockerComposeError.expectedRun(number) }
        if remaining.first == "container" { remaining = remaining.dropFirst() }
        guard let action = remaining.popFirst(), action == "run" || action == "create" else {
            throw DockerComposeError.expectedRun(number)
        }

        var parsed: [(String, String)] = []
        func readValue(_ inline: String?, flag: String) throws -> String {
            if let inline { return inline }
            guard let next = remaining.popFirst(), !next.hasPrefix("--") else {
                throw DockerComposeError.missingFlagValue(flag)
            }
            return next
        }
        func add(_ flag: String, inline: String?, spelling: String) throws {
            if Self.booleans.contains(flag) {
                let value = inline ?? "true"
                guard let enabled = Conversion.cliBoolean(value) else {
                    throw DockerComposeError.invalidFlagValue(spelling)
                }
                parsed.append((flag, String(enabled)))
            } else if Self.values.contains(flag) {
                parsed.append((flag, try readValue(inline, flag: spelling)))
            } else {
                throw DockerComposeError.unknownFlag(spelling)
            }
        }

        while let next = remaining.first, next.hasPrefix("-"), next != "-" {
            remaining = remaining.dropFirst()
            if next == "--" { break }
            if next.hasPrefix("--") {
                let (flag, value) = splitOnce(String(next.dropFirst(2)), at: "=")
                try add(flag == "net" ? "network" : flag, inline: value, spelling: "--" + flag)
            } else {
                var short = next.dropFirst()
                while let character = short.popFirst() {
                    let spelling = "-\(character)"
                    guard let flag = Self.aliases[String(character)] else {
                        throw DockerComposeError.unknownFlag(spelling)
                    }
                    if short.first == "=" {
                        try add(flag, inline: String(short.dropFirst()), spelling: spelling)
                        break
                    }
                    if !Self.booleans.contains(flag) {
                        try add(flag, inline: short.isEmpty ? nil : String(short), spelling: spelling)
                        break
                    }
                    try add(flag, inline: nil, spelling: spelling)
                }
            }
        }

        guard let image = remaining.popFirst(), !image.isEmpty, !image.hasPrefix("-") else {
            throw DockerComposeError.missingImage(number)
        }
        self.image = image
        arguments = Array(remaining)
        options = parsed
    }

    func last(_ flag: String) -> String? { options.last { $0.flag == flag }?.value }

    mutating func service(_ name: String, networks: inout Node, volumes: inout Node) throws -> Node {
        var service: Node = ["image": .yamlString(image)]
        var customNetworks: Node = [:]
        var networkMode: String?
        for (flag, value) in options where flag == "network" {
            if ["host", "none", "bridge", "default"].contains(value) || value.hasPrefix("container:") {
                networkMode = value == "default" ? "bridge" : value
                continue
            }
            let fields = value.contains("=") ? try DockerComposeShell.csvFields(value) : [("name", value)]
            guard let network = fields.first(where: { $0.0 == "name" })?.1, !network.isEmpty else {
                throw DockerComposeError.invalidFlagValue("--network")
            }
            var settings = customNetworks.named(network) ?? [:]
            for (option, parameter) in fields where option != "name" {
                if let parameter, try Self.addNetworkOption(option, parameter, to: &settings) { continue }
                warnings.append(Conversion.unsupported(name, "--network \(option)"))
            }
            customNetworks.define(settings, forKey: network)
        }
        for (flag, value) in options where ["ip", "ip6", "network-alias", "mac-address", "link-local-ip"].contains(flag) {
            if flag == "mac-address", customNetworks.entries.isEmpty {
                service["mac_address"] = .yamlString(value)
                continue
            }
            let network = customNetworks.entries.first?.0 ?? "default"
            var settings = customNetworks.named(network) ?? [:]
            _ = try Self.addNetworkOption(flag == "network-alias" ? "alias" : flag, value, to: &settings)
            customNetworks.define(settings, forKey: network)
        }

        for (flag, value) in options {
            if let field = Conversion.fields.first(where: { $0.flag == flag }) {
                if field.flag == "publish" && networkMode == "host" {
                    warnings.append(Conversion.unsupported(name, "--publish with --network host"))
                    continue
                }
                try Self.addField(field, value, to: &service)
                continue
            }
            switch flag {
            case "mount":
                let mount = try longMount(value, context: name)
                if let source = mount["source"]?.text, mount["type"]?.text == "volume" { declareVolume(source, in: &volumes) }
                service.set(mount, at: "volumes", append: true)
            case "volume":
                let (source, target) = splitMount(value)
                if target != nil, isNamedVolume(source) { declareVolume(source, in: &volumes) }
                service.set(.yamlString(value), at: "volumes", append: true)
            case "env-file":
                service.set(["path": .yamlString(value), "format": "raw"], at: "env_file", append: true)
            case "entrypoint":
                service["entrypoint"] = Node(value.isEmpty ? [] : [.yamlString(value)])
            case "health-cmd":
                service.set(["CMD-SHELL", .yamlString(value)], at: "healthcheck.test")
            case "stop-timeout":
                guard let seconds = Int(value), seconds >= 0 else { throw DockerComposeError.invalidFlagValue("--stop-timeout") }
                service["stop_grace_period"] = .yamlString("\(seconds)s")
            case "ulimit":
                let (limit, raw) = splitOnce(value, at: "=")
                let (soft, hard) = splitOnce(raw ?? "", at: ":")
                guard !limit.isEmpty, let lower = Int(soft), let upper = Int(hard ?? soft) else {
                    throw DockerComposeError.invalidFlagValue("--ulimit")
                }
                var limits = service["ulimits"] ?? [:]
                limits.define(lower == upper ? Node(integerLiteral: lower) :
                    ["soft": Node(integerLiteral: lower), "hard": Node(integerLiteral: upper)], forKey: limit)
                service["ulimits"] = limits
            case "gpus":
                service["gpus"] = try Self.gpus(value)
            case "network", "network-alias", "ip", "ip6", "link-local-ip", "mac-address", "detach", "quiet", "volume-driver":
                continue
            case "rm" where value == "false", "publish-all" where value == "false",
                 "help" where value == "false", "no-trunc" where value == "false":
                continue
            default:
                if let (_, key, measure) = Conversion.blockIOFields.first(where: { $0.0 == flag }) {
                    let (path, rate) = splitOnce(value, at: ":", fromEnd: true)
                    guard let rate else { throw DockerComposeError.invalidFlagValue("--" + flag) }
                    let quantity = Int(rate).map { Node(integerLiteral: $0) } ?? .yamlString(rate)
                    service.set(["path": .yamlString(path), .yamlKey(measure): quantity], at: "blkio_config.\(key)", append: true)
                } else {
                    warnings.append(Conversion.unsupported(name, "--" + flag))
                }
            }
        }
        if let mode = networkMode {
            service["network_mode"] = .yamlString(mode)
            if !customNetworks.entries.isEmpty { warnings.append(Conversion.unsupported(name, "--network")) }
        } else if !customNetworks.entries.isEmpty {
            service["networks"] = customNetworks.entries.allSatisfy { $0.1.entries.isEmpty }
                ? Node(customNetworks.entries.map { .yamlString($0.0) }) : customNetworks
            for (network, _) in customNetworks.entries where networks.named(network) == nil && network != "default" {
                networks.define(["external": .yamlBool(true)], forKey: network)
            }
        }
        if service.value(at: "healthcheck.disable")?.bool == true { service["healthcheck"] = ["disable": .yamlBool(true)] }
        if !arguments.isEmpty { service["command"] = Node(arguments.map(Node.yamlString)) }
        return service
    }

    private static func addField(_ field: Conversion.Field, _ value: String, to service: inout Node) throws {
        let result: Node
        switch field.kind {
        case .boolean:
            result = .yamlBool(value == "true")
        case .integer:
            guard let number = Int(value) else { throw DockerComposeError.invalidFlagValue("--" + field.flag) }
            result = Node(integerLiteral: number)
        case .decimal:
            guard let number = Double(value), number.isFinite else { throw DockerComposeError.invalidFlagValue("--" + field.flag) }
            result = Node(floatLiteral: number)
        case .text:
            result = .yamlString(value)
        case .list, .pairs:
            result = .yamlString(field.key == "volumes_from" ? "container:" + value : value)
        }
        if ["logging.options", "storage_opt", "sysctls"].contains(field.key) {
            let (key, parameter) = splitOnce(value, at: "=")
            guard !key.isEmpty, let parameter else { throw DockerComposeError.invalidFlagValue("--" + field.flag) }
            var pairs = service.value(at: field.key) ?? [:]
            pairs.define(.yamlString(parameter), forKey: key)
            service.set(pairs, at: field.key)
        } else {
            service.set(result, at: field.key, append: field.kind == .list || field.kind == .pairs)
        }
    }

    private static func addNetworkOption(_ option: String, _ value: String, to settings: inout Node) throws -> Bool {
        guard let (_, key) = Conversion.networkFields.first(where: { $0.0 == option }) else { return false }
        switch option {
        case "driver-opt":
            let (name, parameter) = splitOnce(value, at: "=")
            guard let parameter else { throw DockerComposeError.invalidFlagValue("--network") }
            var options = settings[key] ?? [:]
            options.define(.yamlString(parameter), forKey: name)
            settings[key] = options
        case "gw-priority":
            guard let number = Int(value) else { throw DockerComposeError.invalidFlagValue("--network") }
            settings[key] = Node(integerLiteral: number)
        default:
            settings.set(.yamlString(value), at: key, append: ["alias", "link-local-ip"].contains(option))
        }
        return true
    }

    private func declareVolume(_ source: String, in volumes: inout Node) {
        guard isNamedVolume(source), volumes.named(source) == nil else { return }
        var definition: Node = ["name": .yamlString(source)]
        if let driver = last("volume-driver") { definition["driver"] = .yamlString(driver) }
        volumes.define(definition, forKey: source)
    }

    private mutating func longMount(_ raw: String, context: String) throws -> Node {
        var mount: Node = [:]
        let fields = try DockerComposeShell.csvFields(raw)
        let type = fields.first(where: { $0.key == "type" })?.value ?? "volume"
        guard ["bind", "volume", "tmpfs"].contains(type) else { throw DockerComposeError.invalidFlagValue("--mount type") }
        mount["type"] = .yamlString(type)
        if type == "bind" { mount.set(.yamlBool(false), at: "bind.create_host_path") }
        for (key, value) in fields {
            switch (key, value) {
            case ("type", _): break
            case ("src", let value?), ("source", let value?): mount["source"] = .yamlString(value)
            case ("dst", let value?), ("dest", let value?), ("destination", let value?), ("target", let value?):
                mount["target"] = .yamlString(value)
            case ("ro", _), ("readonly", _): mount["read_only"] = .yamlBool(Conversion.cliBoolean(value ?? "true") ?? true)
            case ("bind-propagation", let value?): mount.set(.yamlString(value), at: "bind.propagation")
            case ("volume-nocopy", _): mount.set(.yamlBool(Conversion.cliBoolean(value ?? "true") ?? true), at: "volume.nocopy")
            case ("volume-subpath", let value?): mount.set(.yamlString(value), at: "volume.subpath")
            case ("tmpfs-size", let value?): mount.set(.yamlString(value), at: "tmpfs.size")
            case ("tmpfs-mode", let value?):
                guard let mode = Int(value, radix: 8) else { throw DockerComposeError.invalidFlagValue("--mount tmpfs-mode") }
                mount.set(Node(integerLiteral: mode), at: "tmpfs.mode")
            default: warnings.append(Conversion.unsupported(context, "--mount \(key)"))
            }
        }
        guard mount["target"]?.text?.isEmpty == false else { throw DockerComposeError.invalidFlagValue("--mount target") }
        return mount
    }

    private static func gpus(_ raw: String) throws -> Node {
        if raw == "all" { return "all" }
        if let number = Int(raw), number > 0 { return [["count": Node(integerLiteral: number)]] }
        var request: Node = [:]
        for (key, value) in try DockerComposeShell.csvFields(raw) {
            guard let value else { throw DockerComposeError.invalidFlagValue("--gpus") }
            switch key {
            case "driver": request["driver"] = .yamlString(value)
            case "count":
                if value == "all" { request["count"] = "all" }
                else if let count = Int(value), count > 0 { request["count"] = Node(integerLiteral: count) }
                else { throw DockerComposeError.invalidFlagValue("--gpus") }
            case "device": request["device_ids"] = Node(value.split(separator: ",").map { .yamlString(String($0)) })
            case "capabilities": request["capabilities"] = Node(value.split(separator: ",").map { .yamlString(String($0)) })
            default: throw DockerComposeError.invalidFlagValue("--gpus " + key)
            }
        }
        return [request]
    }
}

func splitOnce(_ input: String, at separator: Character, fromEnd: Bool = false) -> (String, String?) {
    guard let index = fromEnd ? input.lastIndex(of: separator) : input.firstIndex(of: separator) else {
        return (input, nil)
    }
    return (String(input[..<index]), String(input[input.index(after: index)...]))
}

func splitMount(_ input: String) -> (String, String?) {
    var interpolationDepth = 0
    var previous: Character?
    for index in input.indices {
        let char = input[index]
        if char == "{" && previous == "$" { interpolationDepth += 1 }
        if char == "}" && interpolationDepth > 0 { interpolationDepth -= 1 }
        if char == ":" && interpolationDepth == 0 {
            if index == input.index(after: input.startIndex),
               previous?.isASCII == true, previous?.isLetter == true,
               let next = input.dropFirst(2).first, next == "/" || next == "\\" { continue }
            return (String(input[..<index]), String(input[input.index(after: index)...]))
        }
        previous = char
    }
    return (input, nil)
}

func isNamedVolume(_ source: String) -> Bool {
    guard let first = source.first, first.isASCII, first.isLetter || first.isNumber else { return false }
    return source.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }
}

extension Node {
    static func yamlBool(_ value: Bool) -> Node { Node(String(value), .implicit, .plain) }

    func named(_ key: String) -> Node? {
        mapping?.first(where: { $0.key.scalar?.string == key })?.value
    }

    mutating func remove(_ key: Node) {
        guard var mapping else { return }
        mapping[key] = nil
        self = .mapping(mapping)
    }
}
