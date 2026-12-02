import Darwin
import Foundation

enum NATDetectionProtocol: String, CaseIterable, Identifiable, Sendable {
    case rfc3489 = "RFC 3489"
    case rfc5780 = "RFC 5780"

    var id: Self { self }
}

struct STUNServer: Sendable {
    let host: String
    let port: UInt16

    var description: String { "\(host):\(port)" }

    init(_ host: String, port: UInt16 = 3478) {
        self.host = host
        self.port = port
    }

    init(customAddress: String) throws {
        let input = customAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = input.split(separator: ":", omittingEmptySubsequences: false)
        guard let host = parts.first, !host.isEmpty, parts.count <= 2,
              !host.contains(where: { $0.isWhitespace || "/?#@[]\\".contains($0) }) else {
            throw NATDetector.Issue.invalidServer
        }
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = UInt16(parts[1]), port > 0 else { throw NATDetector.Issue.invalidServer }
            self.init(String(host), port: port)
        } else {
            self.init(String(host))
        }
    }
}

enum NATType: Sendable {
    case openInternet, fullCone, restrictedCone, portRestrictedCone, symmetric, udpFirewall

    var title: LocalizedStringResource {
        switch self {
        case .openInternet: "Open Internet (No NAT)"
        case .fullCone: "Full Cone (NAT1)"
        case .restrictedCone: "Address-Restricted Cone (NAT2)"
        case .portRestrictedCone: "Port-Restricted Cone (NAT3)"
        case .symmetric: "Symmetric (NAT4)"
        case .udpFirewall: "UDP Firewall (No NAT)"
        }
    }
}

enum NATBehavior: Sendable {
    case endpointIndependent, addressDependent, addressAndPortDependent

    var title: LocalizedStringResource {
        switch self {
        case .endpointIndependent: "Endpoint-Independent"
        case .addressDependent: "Address-Dependent"
        case .addressAndPortDependent: "Address and Port-Dependent"
        }
    }
}

enum NATDetector {
    struct Result: Sendable {
        let local: STUNEndpoint
        let mapped: STUNEndpoint
        let server: STUNEndpoint
        let latency: Duration
        var type: NATType?
        var mapping: NATBehavior?
        var filtering: NATBehavior?
        var issue: Issue?
    }

    enum Issue: LocalizedError, Sendable {
        case invalidServer, noIPv4Address, noReply, missingAlternate, alternateUnreachable, unexpectedReplySource
        case unconfirmedFiltering, serverRejected(Int), socket(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidServer: String(localized: "Enter a hostname or IPv4 address, optionally followed by a port from 1 to 65535.")
            case .noIPv4Address: String(localized: "The STUN server did not resolve to an IPv4 address.")
            case .noReply: String(localized: "No UDP reply from the STUN server. Check the connection or try another server.")
            case .missingAlternate: String(localized: "The STUN server did not advertise a distinct alternate address and port for this protocol.")
            case .alternateUnreachable: String(localized: "The STUN server’s alternate endpoint did not reply. Try another server.")
            case .unexpectedReplySource: String(localized: "The STUN server replied from an unexpected address or port. Try another server.")
            case .unconfirmedFiltering: String(localized: "The STUN server did not confirm its change request. Try another server to verify filtering.")
            case .serverRejected(let code): String(localized: "The STUN server rejected the request (error \(code)).")
            case .socket(let code): String(localized: "UDP socket error: \(String(cString: strerror(code))).")
            }
        }
    }

    static func detect(server: STUNServer, mode: NATDetectionProtocol) async throws -> Result {
        let worker = Task.detached(priority: .userInitiated) {
            try run(server: server, mode: mode)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func run(server: STUNServer, mode: NATDetectionProtocol) throws -> Result {
        let endpoints = try STUNEndpoint.resolve(host: server.host, port: server.port)
        var partial: Result?
        var lastIssue: Issue = .noReply
        for endpoint in endpoints.prefix(3) {
            try Task.checkCancellation()
            do {
                let result = try detect(at: endpoint, mode: mode)
                if result.type != nil { return result }
                if partial == nil { partial = result }
            } catch let issue as Issue {
                lastIssue = issue
            }
        }
        if let partial { return partial }
        throw lastIssue
    }

    private static func detect(at primary: STUNEndpoint, mode: NATDetectionProtocol) throws -> Result {
        let socket = try STUNSocket(destination: primary, mode: mode)
        guard let baseline = try socket.binding(to: primary, allowLegacyMapping: mode == .rfc5780) else { throw Issue.noReply }
        var result = Result(local: socket.local, mapped: baseline.mapped, server: primary, latency: baseline.latency)
        guard let alternate = baseline.alternate, alternate.address != primary.address, alternate.port != primary.port else {
            result.issue = .missingAlternate
            return result
        }

        do {
            switch mode {
            case .rfc3489:
                result.type = try classicType(on: socket, primary: primary, alternate: alternate, mapped: baseline.mapped)
            case .rfc5780:
                try discoverBehavior(on: socket, primary: primary, alternate: alternate, result: &result)
            }
        } catch let issue as Issue {
            result.issue = issue
        }
        return result
    }

    private static func classicType(on socket: STUNSocket, primary: STUNEndpoint, alternate: STUNEndpoint,
                                    mapped: STUNEndpoint) throws -> NATType {
        if try socket.binding(to: primary, change: .addressAndPort, expecting: alternate) != nil {
            return mapped == socket.local ? .openInternet : .fullCone
        }

        let alternateMapping = try map(on: socket, to: alternate)
        if mapped != socket.local, alternateMapping != mapped { return .symmetric }
        try confirmChange(on: socket, primary: primary, expected: alternate, change: .addressAndPort)
        if mapped == socket.local { return .udpFirewall }

        let portOnly = STUNEndpoint(address: primary.address, port: alternate.port)
        if try socket.binding(to: primary, change: .port, expecting: portOnly) != nil { return .restrictedCone }
        _ = try map(on: socket, to: portOnly)
        try confirmChange(on: socket, primary: primary, expected: portOnly, change: .port)
        return .portRestrictedCone
    }

    private static func discoverBehavior(on socket: STUNSocket, primary: STUNEndpoint, alternate: STUNEndpoint,
                                         result: inout Result) throws {
        let portOnly = STUNEndpoint(address: primary.address, port: alternate.port)
        let addressOnly = STUNEndpoint(address: alternate.address, port: primary.port)
        let filtering: NATBehavior

        // RFC 5780 filtering must run before contacting the alternate endpoints from this socket.
        if try socket.binding(to: primary, change: .addressAndPort, expecting: alternate) != nil {
            filtering = .endpointIndependent
            result.filtering = filtering
        } else if try socket.binding(to: primary, change: .port, expecting: portOnly) != nil {
            filtering = .addressDependent
        } else {
            filtering = .addressAndPortDependent
        }

        let mapping: NATBehavior
        if result.mapped == socket.local {
            mapping = .endpointIndependent
        } else {
            let addressMapping = try map(on: socket, to: addressOnly)
            if addressMapping == result.mapped {
                mapping = .endpointIndependent
            } else {
                let alternateMapping = try map(on: socket, to: alternate)
                mapping = addressMapping == alternateMapping ? .addressDependent : .addressAndPortDependent
            }
        }
        result.mapping = mapping

        if mapping != .endpointIndependent {
            // When the mapping varies by destination, two timeouts can also reflect incompatible mappings.
            if filtering != .addressAndPortDependent { result.filtering = filtering }
            result.type = .symmetric
            return
        }

        if filtering != .endpointIndependent {
            _ = try map(on: socket, to: alternate)
            try confirmChange(on: socket, primary: primary, expected: alternate, change: .addressAndPort)
        }
        if filtering == .addressAndPortDependent {
            _ = try map(on: socket, to: portOnly)
            try confirmChange(on: socket, primary: primary, expected: portOnly, change: .port)
        }
        result.filtering = filtering

        if result.mapped == socket.local {
            result.type = filtering == .endpointIndependent ? .openInternet : .udpFirewall
        } else {
            switch filtering {
            case .endpointIndependent: result.type = .fullCone
            case .addressDependent: result.type = .restrictedCone
            case .addressAndPortDependent: result.type = .portRestrictedCone
            }
        }
    }

    private static func map(on socket: STUNSocket, to endpoint: STUNEndpoint) throws -> STUNEndpoint {
        guard let binding = try socket.binding(to: endpoint) else { throw Issue.alternateUnreachable }
        return binding.mapped
    }

    // Once a direct request has opened the relevant path, a retry separates filtering from a silent server.
    private static func confirmChange(on socket: STUNSocket, primary: STUNEndpoint, expected: STUNEndpoint,
                                      change: STUNRequest.Change) throws {
        guard try socket.binding(to: primary, change: change, expecting: expected) != nil else {
            throw Issue.unconfirmedFiltering
        }
    }
}
