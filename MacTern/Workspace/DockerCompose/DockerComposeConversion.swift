import Foundation
import Yams

struct DockerComposeResult {
    var text: String
    var warnings: [String]
}

struct DockerRunFormat: Equatable {
    enum Command: String, CaseIterable {
        case run = "docker run"
        case containerRun = "docker container run"
        case create = "docker create"
    }

    var command = Command.run
    var multiline = true
    var detached = true
    var removeOnExit = false
    var longFlags = false
    var equalsSeparator = false
}

enum DockerComposeError: LocalizedError {
    case shellQuoting
    case shellSyntax
    case invalidCSV
    case expectedRun(Int)
    case missingImage(Int)
    case duplicateContainerName(String)
    case missingFlagValue(String)
    case invalidFlagValue(String)
    case unknownFlag(String)
    case invalidYAML
    case yamlSyntax(Int, Int, String)
    case invalidMapping(String)
    case duplicateKey(String)
    case complexYAML
    case noServices
    case noConvertibleServices

    var errorDescription: String? {
        switch self {
        case .shellQuoting:
            String(localized: "Check the shell quotes and line continuations.")
        case .shellSyntax:
            String(localized: "Paste Docker commands without pipes, redirects, or shell substitutions other than $(pwd).")
        case .invalidCSV:
            String(localized: "Check the comma-separated Docker option and its quotes.")
        case .expectedRun(let number):
            String(localized: "Command \(number) must be a Docker run or create command.")
        case .missingImage(let number):
            String(localized: "Command \(number) is missing a Docker image.")
        case .duplicateContainerName(let name):
            String(localized: "More than one service uses the container name \(name).")
        case .missingFlagValue(let flag):
            String(localized: "Provide a value for \(flag).")
        case .invalidFlagValue(let flag):
            String(localized: "Check the value for \(flag).")
        case .unknownFlag(let flag):
            String(localized: "Unknown Docker option \(flag).")
        case .invalidYAML:
            String(localized: "Enter a Compose YAML mapping.")
        case .yamlSyntax(let line, let column, let problem):
            String(localized: "YAML error on line \(line), column \(column) (\(problem)).")
        case .invalidMapping(let key):
            String(localized: "The Compose field \(key) must be a mapping.")
        case .duplicateKey(let key):
            String(localized: "The YAML mapping repeats the key \(key).")
        case .complexYAML:
            String(localized: "The Compose YAML contains too many nested or expanded values.")
        case .noServices:
            String(localized: "The Compose file has no services to convert.")
        case .noConvertibleServices:
            String(localized: "The Compose file has no services with an image.")
        }
    }
}

enum DockerComposeConversion {
    struct Field {
        enum Kind { case text, list, pairs, boolean, integer, decimal }
        var flag: String
        var key: String
        var kind: Kind
        var short: String?

        init(_ flag: String, _ key: String, _ kind: Kind = .text, _ short: String? = nil) {
            self.flag = flag
            self.key = key
            self.kind = kind
            self.short = short
        }
    }

    static let fields: [Field] = [
        .init("name", "container_name"), .init("hostname", "hostname", .text, "h"),
        .init("domainname", "domainname"), .init("user", "user", .text, "u"),
        .init("workdir", "working_dir", .text, "w"), .init("platform", "platform"),
        .init("env", "environment", .pairs, "e"), .init("label", "labels", .pairs, "l"),
        .init("label-file", "label_file", .list), .init("publish", "ports", .list, "p"),
        .init("expose", "expose", .list), .init("tmpfs", "tmpfs", .list),
        .init("restart", "restart"), .init("pull", "pull_policy"),
        .init("interactive", "stdin_open", .boolean, "i"), .init("tty", "tty", .boolean, "t"),
        .init("init", "init", .boolean), .init("privileged", "privileged", .boolean),
        .init("read-only", "read_only", .boolean), .init("oom-kill-disable", "oom_kill_disable", .boolean),
        .init("use-api-socket", "use_api_socket", .boolean),
        .init("cap-add", "cap_add", .list), .init("cap-drop", "cap_drop", .list),
        .init("security-opt", "security_opt", .list), .init("device", "devices", .list),
        .init("device-cgroup-rule", "device_cgroup_rules", .list),
        .init("dns", "dns", .list), .init("dns-opt", "dns_opt", .list), .init("dns-search", "dns_search", .list),
        .init("add-host", "extra_hosts", .pairs), .init("group-add", "group_add", .list),
        .init("sysctl", "sysctls", .pairs), .init("storage-opt", "storage_opt", .pairs),
        .init("annotation", "annotations", .pairs), .init("link", "external_links", .list),
        .init("volumes-from", "volumes_from", .list),
        .init("ipc", "ipc"), .init("pid", "pid"), .init("uts", "uts"), .init("userns", "userns_mode"),
        .init("cgroupns", "cgroup"), .init("cgroup-parent", "cgroup_parent"),
        .init("runtime", "runtime"), .init("isolation", "isolation"),
        .init("shm-size", "shm_size"), .init("stop-signal", "stop_signal"),
        .init("memory", "mem_limit", .text, "m"), .init("memory-reservation", "mem_reservation"),
        .init("memory-swap", "memswap_limit"), .init("memory-swappiness", "mem_swappiness", .integer),
        .init("cpus", "cpus", .decimal), .init("cpu-count", "cpu_count", .integer),
        .init("cpu-percent", "cpu_percent", .integer), .init("cpu-shares", "cpu_shares", .integer, "c"),
        .init("cpu-period", "cpu_period", .integer), .init("cpu-quota", "cpu_quota", .integer),
        .init("cpu-rt-period", "cpu_rt_period", .integer), .init("cpu-rt-runtime", "cpu_rt_runtime", .integer),
        .init("cpuset-cpus", "cpuset"), .init("oom-score-adj", "oom_score_adj", .integer),
        .init("pids-limit", "pids_limit", .integer),
        .init("log-driver", "logging.driver"), .init("log-opt", "logging.options", .pairs),
        .init("health-interval", "healthcheck.interval"), .init("health-timeout", "healthcheck.timeout"),
        .init("health-start-period", "healthcheck.start_period"), .init("health-start-interval", "healthcheck.start_interval"),
        .init("health-retries", "healthcheck.retries", .integer), .init("no-healthcheck", "healthcheck.disable", .boolean),
        .init("blkio-weight", "blkio_config.weight", .integer),
    ]

    static let blockIOFields = [
        ("blkio-weight-device", "weight_device", "weight"),
        ("device-read-bps", "device_read_bps", "rate"), ("device-write-bps", "device_write_bps", "rate"),
        ("device-read-iops", "device_read_iops", "rate"), ("device-write-iops", "device_write_iops", "rate"),
    ]

    static let networkFields = [
        ("ip", "ipv4_address"), ("ip6", "ipv6_address"), ("alias", "aliases"),
        ("mac-address", "mac_address"), ("link-local-ip", "link_local_ips"),
        ("gw-priority", "gw_priority"), ("driver-opt", "driver_opts"),
    ]

    static func document(_ input: String) throws -> Node {
        let parsed: Node?
        do {
            parsed = try Yams.compose(yaml: input)
        } catch let error as YamlError {
            switch error {
            case .scanner(_, let problem, let mark, _), .parser(_, let problem, let mark, _),
                 .composer(_, let problem, let mark, _):
                throw DockerComposeError.yamlSyntax(mark.line, mark.column, problem)
            case .duplicatedKeysInMapping(let keys, _):
                throw DockerComposeError.duplicateKey(keys.sorted().joined(separator: ", "))
            default:
                throw DockerComposeError.invalidYAML
            }
        }
        guard let parsed, parsed.mapping != nil else {
            throw DockerComposeError.invalidYAML
        }
        var remaining = 100_000
        return try resolveMerges(parsed, depth: 0, remaining: &remaining)
    }

    static func serviceMap(_ root: Node) throws -> Node.Mapping {
        if let services = root["services"] {
            guard let mapping = services.mapping else { throw DockerComposeError.invalidMapping("services") }
            return mapping
        }
        // Legacy Compose v1 put services directly at the top level.
        let legacy = root.entries.filter { key, value in
            !key.hasPrefix("x-") && (value["image"] != nil || value["build"] != nil)
        }
        return Node.Mapping(legacy.map { (.yamlKey($0.0), $0.1) })
    }

    private static func resolveMerges(_ node: Node, depth: Int, remaining: inout Int) throws -> Node {
        remaining -= 1
        guard depth < 80, remaining > 0 else { throw DockerComposeError.complexYAML }
        if let sequence = node.sequence {
            return Node(try sequence.map { try resolveMerges($0, depth: depth + 1, remaining: &remaining) },
                        node.tag, sequence.style)
        }
        guard let mapping = node.mapping else { return node }
        var merged = Node([(Node, Node)](), node.tag, mapping.style)
        var keys: Set<String> = []
        var own: [(Node, Node)] = []
        for (key, value) in mapping {
            guard let name = key.scalar?.string else { throw DockerComposeError.invalidYAML }
            guard keys.insert(name).inserted else { throw DockerComposeError.duplicateKey(name) }
            let resolved = try resolveMerges(value, depth: depth + 1, remaining: &remaining)
            if key.tag.rawValue == Tag.Name.merge.rawValue {
                for parent in (resolved.sequence.map { Array($0) } ?? [resolved]).reversed() {
                    guard let inherited = parent.mapping else { throw DockerComposeError.invalidMapping("<<") }
                    for (inheritedKey, inheritedValue) in inherited {
                        merged[inheritedKey] = inheritedValue
                    }
                }
            } else {
                own.append((.yamlKey(name), resolved))
            }
        }
        for (key, value) in own { merged[key] = value }
        return merged
    }

    static func cliBoolean(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "true", "t", "1": true
        case "false", "f", "0": false
        default: nil
        }
    }

    static func durationSeconds(_ value: String) -> String? {
        if let whole = Int(value), whole >= 0 { return String(whole) }
        let units: [(String, Double)] = [("ms", 0.001), ("us", 0.000001), ("µs", 0.000001),
                                         ("ns", 0.000000001), ("s", 1), ("m", 60), ("h", 3600)]
        var rest = value[...]
        var total = 0.0
        while !rest.isEmpty {
            let number = rest.prefix { $0.isNumber || $0 == "." }
            rest = rest.dropFirst(number.count)
            guard let amount = Double(number),
                  let (unit, scale) = units.first(where: { rest.hasPrefix($0.0) }) else { return nil }
            total += amount * scale
            rest = rest.dropFirst(unit.count)
        }
        guard !value.isEmpty, let seconds = Int(exactly: total) else { return nil }
        return String(seconds)
    }

    static func unsupported(_ context: String, _ key: String) -> String {
        String(localized: "\(context): \(key) has no equivalent in the output.")
    }
}

extension Node {
    static func yamlKey(_ value: String) -> Node {
        let plain = Node(value)
        return plain.tag.rawValue == Tag.Name.str.rawValue ? plain : Node(value, .implicit, .doubleQuoted)
    }

    static func yamlString(_ value: String) -> Node {
        let plain = Node(value)
        let quote = plain.tag.rawValue != Tag.Name.str.rawValue || value.contains(":") || value.contains("\n") || value.isEmpty
        return Node(value, .implicit, quote ? .doubleQuoted : .any)
    }

    var text: String? { null == nil ? scalar?.string : nil }

    var entries: [(String, Node)] {
        mapping?.compactMap { key, value in key.scalar.map { ($0.string, value) } } ?? []
    }

    var items: [Node] {
        if let sequence { return Array(sequence) }
        return null == nil ? [self] : []
    }

    func value(at path: String) -> Node? {
        path.split(separator: ".").reduce(Optional(self)) { $0?[String($1)] }
    }

    mutating func set(_ value: Node, at path: String, append: Bool = false) {
        let segments = path.split(separator: ".", maxSplits: 1)
        let key = String(segments[0])
        if segments.count > 1 {
            var child = self[key] ?? [:]
            child.set(value, at: String(segments[1]), append: append)
            self[key] = child
        } else {
            self[key] = append ? Node((self[key]?.items ?? []) + [value]) : value
        }
    }

    mutating func define(_ value: Node, forKey key: String) {
        let node = Node.yamlKey(key)
        self[node] = value
    }
}
