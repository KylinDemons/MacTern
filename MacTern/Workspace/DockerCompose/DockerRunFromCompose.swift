import Foundation
import Yams

extension DockerComposeConversion {
    static func run(from input: String, format: DockerRunFormat = .init()) throws -> DockerComposeResult {
        var conversion = try ComposeToRun(input, format: format)
        return try conversion.convert()
    }
}

private struct ComposeToRun {
    typealias Conversion = DockerComposeConversion

    let root: Node
    let services: [(String, Node)]
    let volumes: Node
    let networks: Node
    let format: DockerRunFormat
    var warnings: [String] = []

    init(_ input: String, format: DockerRunFormat) throws {
        root = try Conversion.document(input)
        let entries = try Conversion.serviceMap(root)
        services = entries.compactMap { key, value in key.scalar.map { ($0.string, value) } }
        guard !services.isEmpty else { throw DockerComposeError.noServices }
        self.format = format
        for key in ["volumes", "networks"] {
            if let value = root[key], value.mapping == nil && value.null == nil {
                throw DockerComposeError.invalidMapping(key)
            }
        }
        volumes = root["volumes"].flatMap { $0.mapping.map(Node.mapping) } ?? [:]
        var networks = root["networks"].flatMap { $0.mapping.map(Node.mapping) } ?? [:]
        let defaultUsers = services.filter { _, service in
            service["image"]?.text?.isEmpty == false && service["network_mode"]?.text == nil &&
                (service["networks"]?.items.isEmpty != false)
        }
        let explicitDefault = services.contains { _, service in
            service["networks"]?.named("default") != nil ||
                service["networks"]?.sequence?.contains(where: { $0.text == "default" }) == true
        }
        if networks.named("default") == nil && (defaultUsers.count > 1 || explicitDefault) {
            let project = root["name"]?.text ?? "compose"
            networks["default"] = ["name": .yamlString(project + "_default")]
        }
        self.networks = networks
    }

    mutating func convert() throws -> DockerComposeResult {
        let serviceKeys = Set(services.map(\.0))
        let knownTopLevel = Set(["services", "volumes", "networks", "name", "version"])
        for (key, _) in root.entries where !knownTopLevel.contains(key) && !key.hasPrefix("x-") && !serviceKeys.contains(key) {
            warnings.append(Conversion.unsupported("Compose", key))
        }
        var commands: [String] = []
        for (name, network) in networks.entries where !isExternal(network) {
            commands.append(resource(name, network, network: true))
        }
        for (name, volume) in volumes.entries where !isExternal(volume) {
            commands.append(resource(name, volume, network: false))
        }

        var converted = 0
        for (name, service) in orderedServices() {
            guard let image = service["image"]?.text, !image.isEmpty else {
                warnings.append(String(localized: "\(name): an image is required to generate docker run."))
                continue
            }
            guard !image.hasPrefix("-") else { throw DockerComposeError.invalidFlagValue("image") }
            let command = try container(name, service, image: image)
            commands.append(command)
            converted += 1
        }
        guard converted > 0 else { throw DockerComposeError.noConvertibleServices }
        var seen: Set<String> = []
        return DockerComposeResult(text: commands.joined(separator: format.multiline ? "\n\n" : "\n") + "\n",
                                   warnings: warnings.filter { seen.insert($0).inserted })
    }

    private mutating func orderedServices() -> [(String, Node)] {
        let byName = Dictionary(uniqueKeysWithValues: services)
        var ordered: [(String, Node)] = []
        var visiting: Set<String> = []
        var finished: Set<String> = []
        for (name, _) in services {
            var stack = [(name, false)]
            while let (key, expanded) = stack.popLast() {
                guard !finished.contains(key), let service = byName[key] else { continue }
                if expanded {
                    visiting.remove(key)
                    finished.insert(key)
                    ordered.append((key, service))
                } else if visiting.insert(key).inserted {
                    stack.append((key, true))
                    stack += dependencies(service).reversed().map { ($0, false) }
                } else {
                    warnings.append(String(localized: "\(key): the Compose services contain a circular dependency."))
                }
            }
        }
        return ordered
    }

    private func dependencies(_ service: Node) -> [String] {
        let dependsOn = service["depends_on"]
        let named = dependsOn?.entries.map(\.0) ?? []
        let shorthand = dependsOn?.sequence?.compactMap(\.text) ?? []
        let links = (service["links"]?.items ?? []).compactMap { $0.text.map { splitOnce($0, at: ":").0 } }
        let namespaces = ["network_mode", "ipc", "pid"].compactMap { field -> String? in
            guard let mode = service[field]?.text, mode.hasPrefix("service:") else { return nil }
            return String(mode.dropFirst("service:".count))
        }
        let inherited = (service["volumes_from"]?.items ?? []).compactMap { $0.text.map { splitOnce($0, at: ":").0 } }
        return named + shorthand + links + namespaces + inherited
    }

    private func containerName(_ service: String) -> String {
        services.first(where: { $0.0 == service })?.1["container_name"]?.text ?? service
    }

    private mutating func container(_ name: String, _ service: Node, image: String) throws -> String {
        var command = RunLine(format.command.rawValue, format: format)
        if format.detached && format.command != .create { command.flag("detach", short: "d") }
        let restartPolicy = service["restart"]?.text ?? deployRestart(service)
        if format.removeOnExit {
            if let restartPolicy, restartPolicy != "no" {
                warnings.append(Conversion.unsupported(name, "--rm with restart"))
            } else {
                command.flag("rm")
            }
        }
        command.option("name", service["container_name"]?.text ?? name, interpolating: service["container_name"] != nil)
        if let restartPolicy { command.option("restart", restartPolicy) }
        addNetworks(service, to: &command, context: name)

        var known = Set(["image", "container_name", "restart", "command", "entrypoint", "volumes", "env_file", "network_mode",
                         "networks", "stop_grace_period", "ulimits", "gpus", "deploy", "links", "depends_on"])
        let special = Set(["container_name", "restart", "links", "ports", "devices", "volumes_from",
                           "pid", "ipc", "pull_policy", "healthcheck.disable"])
        let healthcheckDisabled = service.value(at: "healthcheck.disable")?.bool == true ||
            service.value(at: "healthcheck.test")?.sequence?.first?.text == "NONE"
        for field in Conversion.fields {
            known.insert(field.key)
            guard !special.contains(field.key), !(healthcheckDisabled && field.key.hasPrefix("healthcheck.")),
                  let node = service.value(at: field.key) ?? deployResource(field.key, service) else { continue }
            switch field.kind {
            case .boolean:
                if let raw = node.text, let value = Conversion.cliBoolean(raw) {
                    if value { command.flag(field.flag, short: field.short) }
                } else if node.null == nil {
                    appendField(field, node, to: &command, context: name, forceLong: true)
                }
            case .pairs:
                for pair in pairArguments(node, host: field.key == "extra_hosts") {
                    command.option(field.flag, pair, short: field.short)
                }
            case .list:
                for item in node.items { appendField(field, item, to: &command, context: name) }
            default:
                if node.null == nil { appendField(field, node, to: &command, context: name) }
            }
        }
        let published = service["ports"]?.items ?? []
        if service["network_mode"]?.text == "host", !published.isEmpty {
            warnings.append(Conversion.unsupported(name, "ports with network_mode: host"))
        } else {
            for port in published {
                if let value = portArgument(port, context: name) { command.option("publish", value, short: "p") }
            }
        }
        for device in service["devices"]?.items ?? [] {
            if let value = device.text { command.option("device", value) }
            else { warnings.append(Conversion.unsupported(name, "devices")) }
        }
        for namespace in ["pid", "ipc"] {
            if let value = service[namespace]?.text {
                command.option(namespace, containerNamespace(value))
            }
        }
        if let policy = service["pull_policy"]?.text {
            switch policy {
            case "always", "missing", "never": command.option("pull", policy)
            case "if_not_present": command.option("pull", "missing")
            default: warnings.append(Conversion.unsupported(name, "pull_policy"))
            }
        }
        for link in service["links"]?.items ?? [] {
            if let value = link.text { command.option("link", remapServiceReference(value)) }
        }
        for inherit in service["volumes_from"]?.items ?? [] {
            if let value = inherit.text {
                let target = value.hasPrefix("container:") ? String(value.dropFirst("container:".count)) : remapServiceReference(value)
                command.option("volumes-from", target)
            }
        }
        for conditions in service["depends_on"]?.entries.map(\.1) ?? [] {
            if let condition = conditions["condition"]?.text, condition != "service_started" {
                warnings.append(Conversion.unsupported(name, "depends_on.\(condition)"))
            }
            if conditions["restart"]?.bool == true { warnings.append(Conversion.unsupported(name, "depends_on.restart")) }
        }

        for entry in service["env_file"]?.items ?? [] {
            if let path = entry.text ?? entry["path"]?.text {
                command.option("env-file", path)
                if entry["format"]?.text != "raw" {
                    warnings.append(String(localized: "\(name): docker run and Compose parse env files differently."))
                }
                if entry["required"]?.bool == false { warnings.append(Conversion.unsupported(name, "env_file.required")) }
            } else { warnings.append(Conversion.unsupported(name, "env_file")) }
        }
        for mount in service["volumes"]?.items ?? [] {
            addMount(mount, to: &command, context: name)
        }
        if let duration = service["stop_grace_period"]?.text {
            if let seconds = Conversion.durationSeconds(duration) { command.option("stop-timeout", seconds) }
            else { warnings.append(Conversion.unsupported(name, "stop_grace_period")) }
        }
        for (limit, value) in service["ulimits"]?.entries ?? [] {
            if let raw = value.text { command.option("ulimit", "\(limit)=\(raw)") }
            else if let soft = value["soft"]?.text, let hard = value["hard"]?.text {
                command.option("ulimit", "\(limit)=\(soft):\(hard)")
            } else { warnings.append(Conversion.unsupported(name, "ulimits.\(limit)")) }
        }
        addBlockIO(service, known: &known, to: &command, context: name)
        known.insert("healthcheck.test")
        if healthcheckDisabled { command.flag("no-healthcheck") }
        else { addHealthcheck(service.value(at: "healthcheck.test"), to: &command, context: name) }
        addGPUs(service, to: &command, context: name)
        warnDeploy(service, context: name)
        warnUnknown(service, known: known, context: name)

        let entrypoint = service["entrypoint"]
        let shellEntrypoint = try arguments(entrypoint, context: name, field: "entrypoint")
        if entrypoint?.null == nil, entrypoint != nil { command.option("entrypoint", shellEntrypoint.first ?? "") }
        command.argument(image)
        for argument in shellEntrypoint.dropFirst() { command.argument(argument, position: true) }
        let runArguments = try arguments(service["command"], context: name, field: "command")
        if service["command"] != nil && service["command"]?.null == nil && runArguments.isEmpty &&
            (entrypoint == nil || entrypoint?.null != nil) {
            warnings.append(Conversion.unsupported(name, "command: []"))
        }
        for argument in runArguments { command.argument(argument, position: true) }
        return finish(command, context: name)
    }

    private mutating func appendField(_ field: Conversion.Field, _ node: Node, to line: inout RunLine,
                                      context: String, forceLong: Bool = false) {
        if let value = node.text {
            line.option(field.flag, value, short: forceLong ? nil : field.short, forceEquals: forceLong)
        } else {
            warnings.append(Conversion.unsupported(context, field.key))
        }
    }

    private mutating func arguments(_ node: Node?, context: String, field: String) throws -> [String] {
        guard let node, node.null == nil else { return [] }
        if let sequence = node.sequence {
            if sequence.contains(where: { $0.text == nil }) { warnings.append(Conversion.unsupported(context, field)) }
            return sequence.compactMap(\.text)
        }
        if let text = node.text { return try DockerComposeShell.arguments(in: text) }
        warnings.append(Conversion.unsupported(context, field))
        return []
    }

    private func containerNamespace(_ input: String) -> String {
        guard input.hasPrefix("service:") else { return input }
        return "container:" + containerName(String(input.dropFirst("service:".count)))
    }

    private func remapServiceReference(_ input: String) -> String {
        let (target, suffix) = splitOnce(input, at: ":")
        return containerName(target) + (suffix.map { ":" + $0 } ?? "")
    }

    private mutating func portArgument(_ node: Node, context: String) -> String? {
        if let short = node.text { return short }
        let keys = Set(["target", "published", "host_ip", "protocol"])
        warnUnknown(node, known: keys, context: context, prefix: "ports.")
        guard let target = node["target"]?.text else {
            warnings.append(Conversion.unsupported(context, "ports.target"))
            return nil
        }
        var value = target
        if let host = node["host_ip"]?.text {
            let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            value = "\(address):\(node["published"]?.text ?? ""):\(value)"
        } else if let published = node["published"]?.text {
            value = "\(published):\(value)"
        }
        if let proto = node["protocol"]?.text, proto != "tcp" { value += "/" + proto }
        return value
    }

    private mutating func addHealthcheck(_ test: Node?, to line: inout RunLine, context: String) {
        if let text = test?.text {
            line.option("health-cmd", text)
        } else if let test = test?.sequence {
            let args = test.dropFirst().compactMap(\.text)
            switch test.first?.text {
            case "CMD-SHELL" where args.count == 1: line.option("health-cmd", args[0])
            case "CMD" where !args.isEmpty && args.count == test.count - 1:
                if args.contains(where: { $0.contains("$") }) {
                    warnings.append(Conversion.unsupported(context, "healthcheck.test interpolation in CMD"))
                } else {
                    line.option("health-cmd", args.map(DockerComposeShell.quote).joined(separator: " "))
                }
            default: warnings.append(Conversion.unsupported(context, "healthcheck.test"))
            }
        }
    }

    private mutating func addBlockIO(_ service: Node, known: inout Set<String>, to line: inout RunLine, context: String) {
        for (flag, key, measure) in Conversion.blockIOFields {
            known.insert("blkio_config." + key)
            for node in service.value(at: "blkio_config." + key)?.items ?? [] {
                if let path = node["path"]?.text, let value = node[measure]?.text {
                    line.option(flag, "\(path):\(value)")
                } else { warnings.append(Conversion.unsupported(context, "blkio_config.\(key)")) }
            }
        }
    }

    private func deployResource(_ key: String, _ service: Node) -> Node? {
        switch key {
        case "cpus": service.value(at: "deploy.resources.limits.cpus")
        case "mem_limit": service.value(at: "deploy.resources.limits.memory")
        case "pids_limit": service.value(at: "deploy.resources.limits.pids")
        case "mem_reservation": service.value(at: "deploy.resources.reservations.memory")
        default: nil
        }
    }

    private func deployRestart(_ service: Node) -> String? {
        let policy = service.value(at: "deploy.restart_policy")
        switch policy?["condition"]?.text {
        case "none": return "no"
        case "any": return "always"
        case "on-failure":
            let count = policy?["max_attempts"]?.text
            return "on-failure" + (count.map { ":" + $0 } ?? "")
        default: return nil
        }
    }

    private mutating func warnDeploy(_ service: Node, context: String) {
        guard let deploy = service["deploy"] else { return }
        let known = Set(["resources.limits.cpus", "resources.limits.memory", "resources.limits.pids",
                         "resources.reservations.memory", "resources.reservations.devices",
                         "restart_policy.condition", "restart_policy.max_attempts"])
        warnUnknown(deploy, known: known, context: context, prefix: "deploy.")
    }

    private mutating func addGPUs(_ service: Node, to line: inout RunLine, context: String) {
        let requests = service["gpus"] ?? service.value(at: "deploy.resources.reservations.devices")
        if requests?.text == "all" {
            line.option("gpus", "all")
            return
        }
        for gpu in requests?.items ?? [] {
            var fields: [String] = []
            if let driver = gpu["driver"]?.text { fields.append("driver=" + driver) }
            if let count = gpu["count"]?.text { fields.append("count=" + count) }
            if let identifiers = gpu["device_ids"]?.items.compactMap(\.text), !identifiers.isEmpty {
                fields.append("device=" + identifiers.joined(separator: ","))
            }
            if let options = gpu["capabilities"]?.items.compactMap(\.text) {
                guard options.contains("gpu") || service["gpus"] != nil else {
                    warnings.append(Conversion.unsupported(context, "deploy.resources.reservations.devices"))
                    continue
                }
                let filtered = options.filter { $0 != "gpu" }
                if !filtered.isEmpty { fields.append("capabilities=" + filtered.joined(separator: ",")) }
            }
            warnUnknown(gpu, known: ["driver", "count", "device_ids", "capabilities"], context: context, prefix: "gpus.")
            if fields.isEmpty && gpu.mapping == nil { warnings.append(Conversion.unsupported(context, "gpus")) }
            else { line.option("gpus", fields.isEmpty ? "all" : DockerComposeShell.csv(fields)) }
        }
    }

    private mutating func warnUnknown(_ node: Node, known: Set<String>, context: String, prefix: String = "") {
        for (key, value) in node.entries where !key.hasPrefix("x-") {
            if known.contains(key) { continue }
            let next = key + "."
            let children = Set(known.filter { $0.hasPrefix(next) }.map { String($0.dropFirst(next.count)) })
            if !children.isEmpty && value.mapping != nil {
                warnUnknown(value, known: children, context: context, prefix: prefix + next)
            } else if value.null == nil {
                warnings.append(Conversion.unsupported(context, prefix + key))
            }
        }
    }

    private mutating func finish(_ line: RunLine, context: String) -> String {
        if line.unsupportedExpansion {
            warnings.append(String(localized: "\(context): replace unsupported Compose variable expressions before running the command."))
        }
        return line.text
    }
}

private struct RunLine {
    let prefix: String
    let format: DockerRunFormat
    var parts: [String] = []
    var unsupportedExpansion = false

    init(_ prefix: String, format: DockerRunFormat) {
        self.prefix = prefix
        self.format = format
    }

    var text: String { ([prefix] + parts).joined(separator: format.multiline ? " \\\n  " : " ") }

    func spelling(_ long: String, short: String?) -> String {
        if !format.longFlags, let short { return "-" + short }
        return "--" + long
    }

    mutating func flag(_ long: String, short: String? = nil) {
        parts.append(spelling(long, short: short))
    }

    mutating func option(_ long: String, _ value: String, short: String? = nil,
                         interpolating: Bool = true, forceEquals: Bool = false) {
        let rendered = render(value, interpolating: interpolating)
        parts.append(spelling(long, short: short) + (format.equalsSeparator || forceEquals ? "=" : " ") + rendered)
    }

    mutating func argument(_ value: String, position: Bool = false) {
        let rendered = render(value, interpolating: true)
        if position, let last = parts.last { parts[parts.count - 1] = last + " " + rendered }
        else { parts.append(rendered) }
    }

    private mutating func render(_ value: String, interpolating: Bool) -> String {
        guard interpolating else { return DockerComposeShell.quote(value) }
        let result = DockerComposeShell.composeArgument(value)
        unsupportedExpansion = unsupportedExpansion || result.unsupportedExpansion
        return result.argument
    }
}

private func pairArguments(_ node: Node, host: Bool = false) -> [String] {
    if node.mapping != nil {
        return node.entries.compactMap { key, value in
            let literalKey = key.replacingOccurrences(of: "$", with: "$$")
            if let text = value.text { return "\(literalKey)=\(text)" }
            return value.null == nil ? nil : literalKey
        }
    }
    return node.items.compactMap(\.text).map { value in
        if host && !value.contains("=") {
            let (name, ip) = splitOnce(value, at: ":")
            if let ip { return "\(name)=\(ip)" }
        }
        return value
    }
}

private extension ComposeToRun {
    func isExternal(_ node: Node) -> Bool {
        node["external"]?.bool == true || node["external"]?.mapping != nil
    }

    func resourceName(_ key: String, definition: Node?) -> String {
        if let name = definition?["name"]?.text ?? definition?.value(at: "external.name")?.text {
            return name
        }
        let literalKey = key.replacingOccurrences(of: "$", with: "$$")
        if let project = root["name"]?.text, definition.map(isExternal) == false {
            return "\(project)_\(literalKey)"
        }
        return literalKey
    }

    mutating func resource(_ key: String, _ node: Node, network: Bool) -> String {
        let kind = network ? "network" : "volume"
        let context = "\(kind) \(key)"
        var command = RunLine("docker \(kind) create", format: format)
        if let driver = node["driver"]?.text { command.option("driver", driver, short: "d") }
        for value in node["labels"].map({ pairArguments($0) }) ?? [] { command.option("label", value) }
        for value in node["driver_opts"].map({ pairArguments($0) }) ?? [] { command.option("opt", value, short: "o") }

        var known: Set<String> = ["name", "driver", "driver_opts", "labels", "external"]
        if network {
            known.formUnion(["attachable", "enable_ipv4", "enable_ipv6", "internal", "ipam"])
            for (field, flag) in [("attachable", "attachable"), ("enable_ipv6", "ipv6"), ("internal", "internal")] {
                if node[field]?.bool == true { command.flag(flag) }
            }
            if node["enable_ipv4"]?.bool == false { command.option("ipv4", "false", forceEquals: true) }
            if let ipam = node["ipam"] {
                if let driver = ipam["driver"]?.text { command.option("ipam-driver", driver) }
                for opt in ipam["options"].map({ pairArguments($0) }) ?? [] { command.option("ipam-opt", opt) }
                for config in ipam["config"]?.items ?? [] {
                    for (field, flag) in [("subnet", "subnet"), ("ip_range", "ip-range"), ("gateway", "gateway")] {
                        if let value = config[field]?.text { command.option(flag, value) }
                    }
                    for aux in config["aux_addresses"].map({ pairArguments($0) }) ?? [] { command.option("aux-address", aux) }
                    warnUnknown(config, known: ["subnet", "ip_range", "gateway", "aux_addresses"], context: context,
                                prefix: "ipam.config.")
                }
                warnUnknown(ipam, known: ["driver", "options", "config"], context: context, prefix: "ipam.")
            }
        }
        warnUnknown(node, known: known, context: context)
        command.argument(resourceName(key, definition: node))
        return finish(command, context: context)
    }

    mutating func addNetworks(_ service: Node, to line: inout RunLine, context: String) {
        if let mode = service["network_mode"]?.text {
            line.option("network", containerNamespace(mode))
            if service["networks"]?.items.isEmpty == false { warnings.append(Conversion.unsupported(context, "networks")) }
            return
        }
        let node = service["networks"]
        var attachments = node?.entries ?? []
        if let node, node.mapping == nil {
            attachments = node.items.compactMap { $0.text.map { ($0, [:]) } }
            if attachments.count != node.items.count { warnings.append(Conversion.unsupported(context, "networks")) }
        }
        if attachments.isEmpty && networks.named("default") != nil { attachments = [("default", [:])] }
        for (key, settings) in attachments {
            let definition = networks.named(key)
            if definition == nil && key != "default" {
                warnings.append(String(localized: "\(context): network \(key) needs an existing Docker network."))
            }
            let name = resourceName(key, definition: definition)
            var fields = ["name=" + name]
            for (flag, field) in Conversion.networkFields {
                let values: [String]
                if flag == "driver-opt" {
                    values = settings[field].map { pairArguments($0) } ?? []
                } else {
                    values = settings[field]?.items.compactMap(\.text) ?? []
                }
                fields += values.map { flag + "=" + $0 }
            }
            warnUnknown(settings, known: Set(Conversion.networkFields.map(\.1)), context: context, prefix: "networks.\(key).")
            line.option("network", fields.count == 1 ? name : DockerComposeShell.csv(fields))
        }
    }

    mutating func addMount(_ node: Node, to line: inout RunLine, context: String) {
        if let short = node.text {
            let (source, target) = splitMount(short)
            if let target {
                let actual = isNamedVolume(source) ? resourceName(source, definition: volumes.named(source)) : localPath(source)
                line.option("volume", "\(actual):\(target)", short: "v")
            } else {
                line.option("volume", short, short: "v")
            }
            return
        }
        guard let type = node["type"]?.text, ["bind", "volume", "tmpfs"].contains(type),
              let target = node["target"]?.text else {
            warnings.append(Conversion.unsupported(context, "volumes.type or volumes.target"))
            return
        }
        let source = node["source"]?.text.map { type == "volume" ? resourceName($0, definition: volumes.named($0)) : localPath($0) }
        let readOnly = node["read_only"]?.bool == true
        let propagation = node.value(at: "bind.propagation")?.text
        let selinux = node.value(at: "bind.selinux")?.text
        let createsPath = node.value(at: "bind.create_host_path")?.bool == true
        var known: Set<String> = ["type", "source", "target", "read_only", "bind.propagation", "bind.create_host_path",
                                  "volume.nocopy", "volume.subpath", "tmpfs.size", "tmpfs.mode"]
        if type == "bind", createsPath, let source {
            known.insert("bind.selinux")
            let modes = [readOnly ? "ro" : nil, propagation, selinux].compactMap { $0 }.joined(separator: ",")
            let value = "\(source):\(target)" + (modes.isEmpty ? "" : ":" + modes)
            line.option("volume", value, short: "v")
        } else {
            var fields = ["type=" + type, "target=" + target]
            if let source { fields.append("source=" + source) }
            if readOnly { fields.append("readonly") }
            if let propagation { fields.append("bind-propagation=" + propagation) }
            if node.value(at: "volume.nocopy")?.bool == true { fields.append("volume-nocopy") }
            if let path = node.value(at: "volume.subpath")?.text { fields.append("volume-subpath=" + path) }
            if let size = node.value(at: "tmpfs.size")?.text { fields.append("tmpfs-size=" + size) }
            if let raw = node.value(at: "tmpfs.mode"), let mode = raw.int ?? raw.text.flatMap(Int.init), mode >= 0 {
                fields.append("tmpfs-mode=" + String(mode, radix: 8))
            }
            line.option("mount", DockerComposeShell.csv(fields))
        }
        warnUnknown(node, known: known, context: context, prefix: "volumes.")
    }

    func localPath(_ path: String) -> String {
        if path == "." { return "${PWD}" }
        if path.hasPrefix("./") { return "${PWD}/" + path.dropFirst(2) }
        if path == ".." || path.hasPrefix("../") { return "${PWD}/" + path }
        if path.hasPrefix("~/") { return "${HOME}/" + path.dropFirst(2) }
        return path
    }
}
