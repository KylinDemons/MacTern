import Darwin
import Foundation

enum ConnectivityProbe {
    enum Mode: String, CaseIterable, Sendable {
        case ping, trace, ipv6, dns

        var title: LocalizedStringResource {
            switch self {
            case .ping: "Ping"
            case .trace: "Traceroute"
            case .ipv6: "IPv6"
            case .dns: "DNS"
            }
        }
    }

    enum Family: CaseIterable, Sendable {
        case automatic, ipv4, ipv6

        var title: LocalizedStringResource {
            switch self {
            case .automatic: "Automatic"
            case .ipv4: "IPv4"
            case .ipv6: "IPv6"
            }
        }

        var socketFamily: Int32 {
            switch self {
            case .automatic: AF_UNSPEC
            case .ipv4: AF_INET
            case .ipv6: AF_INET6
            }
        }
    }

    enum RecordType: String, CaseIterable, Sendable {
        case a = "A", aaaa = "AAAA", ptr = "PTR"
        case cname = "CNAME", mx = "MX", txt = "TXT", ns = "NS"
        static let systemTypes: [Self] = [.a, .aaaa, .ptr]
    }

    struct Request: Sendable {
        let mode: Mode
        let target: String
        var family: Family = .automatic
        var count = 10
        var interval = 1.0
        var maxHops = 30
        var tcpPort: UInt16?
        var recordType: RecordType = .a
        var dnsServer: String?
    }

    struct Address: Hashable, Sendable {
        let value: String
        let family: Family
    }

    struct DNSRecord: Sendable {
        let name: String
        let ttl: String?
        let type: String
        let value: String
    }

    struct DNSResult: Sendable {
        var status: String
        var server: String?
        var milliseconds: Double?
        var records: [DNSRecord] = []
    }

    struct Check: Identifiable, Sendable {
        enum Outcome: Sendable { case passed, failed, skipped }
        let id: String
        let outcome: Outcome
        let detail: String
    }

    enum Event: Sendable {
        case address(Address)
        case pingReply(sequence: Int, milliseconds: Double)
        case pingSent(Int)
        case hop(Hop)
        case check(Check)
        case dns(DNSResult)
        case output(String)
        case status(String)
    }

    struct Hop: Identifiable, Sendable {
        struct Reply: Sendable {
            let address: String?
            let timing: String
        }

        let id: Int
        let replies: [Reply]
        let reachedTarget: Bool

        init?(line: String, destination: String) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first, let hop = Int(first), hop > 0 else { return nil }
            var address: String?
            var value: Substring?
            var replies: [Reply] = []
            var reachedTarget = false
            for field in fields.dropFirst() {
                if field == "*" {
                    replies.append(Reply(address: nil, timing: "*"))
                } else if field == "ms", let value {
                    replies.append(Reply(address: address, timing: "\(value) ms"))
                    if let address, ConnectivityProbe.sameAddress(address, destination) { reachedTarget = true }
                } else if field.hasPrefix("!"), let last = replies.popLast() {
                    replies.append(Reply(address: last.address, timing: "\(last.timing) \(field)"))
                } else if Double(field) != nil {
                    value = field
                } else if ConnectivityProbe.literalFamily(String(field)) != nil {
                    address = String(field)
                }
            }
            self.id = hop
            self.replies = replies
            self.reachedTarget = reachedTarget
        }
    }

    typealias Output = AsyncThrowingStream<Event, Error>.Continuation

    static func events(for request: Request) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { output in
            let worker = Task.detached(priority: .userInitiated) {
                do {
                    switch request.mode {
                    case .ping, .trace:
                        let address = try await primaryAddress(request.target, family: request.family)
                        output.yield(.address(address))
                        if request.mode == .ping {
                            let sent = try await ping(address, count: request.count, interval: request.interval, output: output)
                            output.yield(.pingSent(sent))
                        } else {
                            try await trace(address, maxHops: request.maxHops, output: output)
                        }
                    case .ipv6:
                        try await checkIPv6(request, output: output)
                    case .dns:
                        let result = try await dns(request, output: output)
                        output.yield(.dns(result))
                    }
                    output.finish()
                } catch {
                    output.finish(throwing: error)
                }
            }
            output.onTermination = { _ in worker.cancel() }
        }
    }

    static func target(from input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains("\0") else { return nil }
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        if literalFamily(value) != nil { return value }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard !value.isEmpty, !value.hasPrefix("-"), !value.hasPrefix("."),
              value.unicodeScalars.allSatisfy(allowed.contains),
              let host = URL(string: "http://\(value)")?.host, host.utf8.count <= 254 else { return nil }
        let labels = host.dropLast(host.hasSuffix(".") ? 1 : 0).split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 }) else { return nil }
        return host
    }

    static func literalFamily(_ value: String) -> Family? {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, value, &ipv4) == 1 { return .ipv4 }
        let parts = value.split(separator: "%", omittingEmptySubsequences: false)
        guard let ip = parts.first, parts.count <= 2 else { return nil }
        if parts.count == 2 {
            let zone = parts[1]
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
            guard !zone.isEmpty, zone.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, String(ip), &ipv6) == 1 ? .ipv6 : nil
    }

    private static func sameAddress(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        var left = in6_addr()
        var right = in6_addr()
        let leftIP = String(lhs.prefix { $0 != "%" })
        let rightIP = String(rhs.prefix { $0 != "%" })
        guard inet_pton(AF_INET6, leftIP, &left) == 1, inet_pton(AF_INET6, rightIP, &right) == 1 else { return false }
        return withUnsafeBytes(of: left) { a in withUnsafeBytes(of: right) { a.elementsEqual($0) } }
    }

    private struct Resolution: Sendable {
        var code: Int32 = 0
        var addresses: [Address] = []
        var hostname: String?
    }

    private static func resolve(_ target: String, family: Family, reverse: Bool = false) async -> Resolution {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = family.socketFamily
                hints.ai_socktype = SOCK_STREAM
                if reverse || literalFamily(target) != nil { hints.ai_flags = AI_NUMERICHOST }
                var list: UnsafeMutablePointer<addrinfo>?
                let code = getaddrinfo(target, nil, &hints, &list)
                guard code == 0, let list else {
                    continuation.resume(returning: Resolution(code: code))
                    return
                }
                defer { freeaddrinfo(list) }
                var result = Resolution()
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if reverse {
                    result.code = getnameinfo(list.pointee.ai_addr, list.pointee.ai_addrlen, &host,
                                              socklen_t(host.count), nil, 0, NI_NAMEREQD)
                    if result.code == 0 { result.hostname = String(cString: host) }
                } else {
                    var entry: UnsafeMutablePointer<addrinfo>? = list
                    while let info = entry?.pointee {
                        entry = info.ai_next
                        guard info.ai_family == AF_INET || info.ai_family == AF_INET6,
                              getnameinfo(info.ai_addr, info.ai_addrlen, &host,
                                          socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
                        let address = Address(value: String(cString: host), family: info.ai_family == AF_INET ? .ipv4 : .ipv6)
                        if !result.addresses.contains(address) { result.addresses.append(address) }
                    }
                }
                continuation.resume(returning: result)
            }
        }
    }

    private static func primaryAddress(_ target: String, family: Family) async throws -> Address {
        let result = await resolve(target, family: family)
        try Task.checkCancellation()
        guard let address = result.addresses.first else {
            throw MacTernError(message: resolutionStatus(result.code))
        }
        return address
    }

    private static func resolutionStatus(_ code: Int32) -> String {
        switch code {
        case 0, EAI_NONAME, EAI_NODATA, EAI_ADDRFAMILY:
            String(localized: "No matching address or name")
        case EAI_AGAIN:
            String(localized: "Temporary system resolver failure")
        default:
            String(localized: "System resolver error: \(String(cString: gai_strerror(code)))")
        }
    }

    private static func command(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                                output: Output, stdoutLine: (@Sendable (String) -> Void)? = nil) async throws -> CommandOutput {
        try Task.checkCancellation()
        return try await CommandRunner.run("/usr/bin/env", arguments: ["LC_ALL=C", "HOME=/var/empty", executable] + arguments,
                                           timeout: timeout, outputLimit: 131_072,
                                           stderrLine: { output.yield(.output($0)) },
                                           stdoutLine: { line in
                                               output.yield(.output(line))
                                               stdoutLine?(line)
                                           })
    }

    private static func ping(_ address: Address, count: Int, interval: Double, output: Output,
                             streamReplies: Bool = true) async throws -> Int {
        let executable = address.family == .ipv6 ? "/sbin/ping6" : "/sbin/ping"
        let arguments = ["-n", "-c", String(count), "-i", String(interval), address.value]
        let result = try await command(executable, arguments, timeout: Double(count) * interval + 16, output: output) { line in
            if streamReplies, let reply = pingReply(line) { output.yield(.pingReply(sequence: reply.0, milliseconds: reply.1)) }
        }
        let lines = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n")
        let summary = lines.first { $0.contains("packets transmitted") || $0.contains("packet transmitted") }
        guard let sent = summary?.split(separator: " ").first.flatMap({ Int($0) }) else {
            try result.checkStatus()
            throw MacTernError(message: String(localized: "Ping did not return a packet summary."))
        }
        if sent == 0 { try result.checkStatus() }
        if !streamReplies { return lines.contains { pingReply(String($0)) != nil } ? 1 : 0 }
        return sent
    }

    private static func pingReply(_ line: String) -> (Int, Double)? {
        guard let match = line.firstMatch(of: #/icmp_seq=(\d+).*time[=<]([0-9.]+)\s*ms/#),
              let sequence = Int(match.1), let time = Double(match.2) else { return nil }
        return (sequence + 1, time)
    }

    private static func trace(_ address: Address, maxHops: Int, output: Output) async throws {
        let executable = address.family == .ipv6 ? "/usr/sbin/traceroute6" : "/usr/sbin/traceroute"
        let arguments = ["-n", "-m", String(maxHops), "-q", "3", "-w", "2", address.value]
        let result = try await command(executable, arguments, timeout: Double(maxHops * 6 + 10), output: output) { line in
            if let hop = Hop(line: line, destination: address.value) { output.yield(.hop(hop)) }
        }
        try result.checkStatus()
        let hops = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").compactMap {
            Hop(line: String($0), destination: address.value)
        }
        if hops.contains(where: \.reachedTarget) {
            output.yield(.status(String(localized: "Destination reached")))
        } else if hops.last?.id == maxHops {
            output.yield(.status(String(localized: "Maximum hops reached")))
        } else {
            output.yield(.status(String(localized: "Trace ended before reaching the destination")))
        }
    }

    private static func checkIPv6(_ request: Request, output: Output) async throws {
        let literal = literalFamily(request.target) == .ipv6
        let resolution = await resolve(request.target, family: .ipv6)
        try Task.checkCancellation()
        let addresses = resolution.addresses.map(\.value).joined(separator: ", ")
        output.yield(.check(Check(id: "AAAA", outcome: literal ? .skipped : (addresses.isEmpty ? .failed : .passed),
                                  detail: literal ? String(localized: "IPv6 address supplied directly") :
                                    (addresses.isEmpty ? resolutionStatus(resolution.code) : addresses))))
        guard let address = resolution.addresses.first else {
            output.yield(.status(resolutionStatus(resolution.code)))
            return
        }
        output.yield(.address(address))
        let route = try await command("/sbin/route", ["-n", "get", "-inet6", address.value], timeout: 5, output: output)
        let routeText = String(decoding: route.stdout, as: UTF8.self)
        let candidate = routeText.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let flags = candidate.first { $0.hasPrefix("flags:") } ?? ""
        let interface = candidate.first { $0.hasPrefix("interface:") }
        let hasRoute = route.status == 0 && interface != nil && !flags.contains("REJECT") && !flags.contains("BLACKHOLE")
        let routeDetail = hasRoute ? interface?.split(separator: " ").last.map(String.init) : nil
        output.yield(.check(Check(id: "Route", outcome: hasRoute ? .passed : .failed,
                                  detail: routeDetail ?? String(localized: "No usable IPv6 route"))))
        do {
            let replied = try await ping(address, count: 1, interval: 1, output: output, streamReplies: false) == 1
            output.yield(.check(Check(id: "ICMPv6", outcome: replied ? .passed : .failed,
                                      detail: replied ? String(localized: "Reply received") : String(localized: "No ICMPv6 reply"))))
        } catch {
            try Task.checkCancellation()
            output.yield(.check(Check(id: "ICMPv6", outcome: .failed, detail: error.localizedDescription)))
        }
        if let port = request.tcpPort {
            let tcp = try await command("/usr/bin/nc", ["-6", "-n", "-z", "-v", "-G", "5", address.value, String(port)],
                                        timeout: 8, output: output)
            let detail = String(decoding: tcp.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            output.yield(.check(Check(id: "TCP \(port)", outcome: tcp.status == 0 ? .passed : .failed,
                                      detail: tcp.status == 0 ? String(localized: "Connection established") :
                                        (detail.isEmpty ? String(localized: "Connection failed") : detail))))
        }
    }

    private static func dns(_ request: Request, output: Output) async throws -> DNSResult {
        let reverse = request.recordType == .ptr
        guard let server = request.dnsServer else {
            let start = ContinuousClock.now
            let result = await resolve(request.target, family: request.recordType == .aaaa ? .ipv6 :
                                       (reverse ? .automatic : .ipv4), reverse: reverse)
            try Task.checkCancellation()
            let duration = start.duration(to: .now).components
            let milliseconds = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
            let values = result.hostname.map { [$0] } ?? result.addresses.map(\.value)
            return DNSResult(status: values.isEmpty ? resolutionStatus(result.code) : String(localized: "Answer received"),
                             milliseconds: milliseconds, records: values.map {
                DNSRecord(name: request.target, ttl: nil, type: request.recordType.rawValue, value: $0)
            })
        }

        var arguments = ["@\(server)", "+noall", "+comments", "+answer", "+stats", "+time=3", "+tries=1"]
        if reverse {
            arguments += ["-x", String(request.target.prefix { $0 != "%" })]
        } else {
            arguments += ["-q", request.target, "-t", request.recordType.rawValue]
        }
        let result = try await command("/usr/bin/dig", arguments, timeout: 10, output: output)
        let text = String(decoding: result.stdout, as: UTF8.self)
        let diagnostics = text + String(decoding: result.stderr, as: UTF8.self)
        let response = text.firstMatch(of: #/status: ([A-Z0-9]+),/#).map { String($0.1) }
        let respondingServer = text.firstMatch(of: #/(?m)^;; SERVER: ([^\n]+)/#).map { String($0.1) }
        let timing = text.firstMatch(of: #/Query time: ([0-9]+) msec/#).flatMap { Double($0.1) }
        let records = text.split(separator: "\n").compactMap { line -> DNSRecord? in
            guard !line.hasPrefix(";") else { return nil }
            let fields = line.split(maxSplits: 4, whereSeparator: \.isWhitespace)
            guard fields.count == 5, Int(fields[1]) != nil else { return nil }
            return DNSRecord(name: String(fields[0]), ttl: String(fields[1]), type: String(fields[3]), value: String(fields[4]))
        }
        let status: String
        if response == "NOERROR", !records.contains(where: { $0.type == request.recordType.rawValue }) {
            status = String(localized: "NOERROR · No records of this type")
        } else if let response {
            status = response
        } else if diagnostics.localizedCaseInsensitiveContains("timed out") {
            status = String(localized: "DNS query timed out")
        } else {
            try result.checkStatus()
            status = String(localized: "No DNS response")
        }
        return DNSResult(status: status, server: respondingServer ?? server, milliseconds: timing, records: records)
    }
}
