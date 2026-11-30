import Foundation
import Network

struct PortScanRequest: Sendable {
    let host: NWEndpoint.Host
    let ports: [UInt16]

    init(host address: String, portRange: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBracketed = address.hasPrefix("[") && address.hasSuffix("]")
        let unwrappedAddress = isBracketed ? String(address.dropFirst().dropLast()) : address
        let permittedHostCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        if let ipv6 = IPv6Address(unwrappedAddress) {
            host = .ipv6(ipv6)
        } else if !isBracketed, !address.isEmpty,
                  address.unicodeScalars.allSatisfy(permittedHostCharacters.contains) {
            host = NWEndpoint.Host(address)
        } else {
            throw PortScanner.Issue.invalidHost
        }

        let entries = portRange.split(omittingEmptySubsequences: false) { $0 == "," || $0 == "，" }
        var selectedPorts = IndexSet()
        for entry in entries {
            let bounds = entry.split(maxSplits: 1, omittingEmptySubsequences: false) { "-–—－".contains($0) }
            guard let first = bounds.first.flatMap({ UInt16($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
                  let last = bounds.last.flatMap({ UInt16($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
                  first > 0, first <= last else {
                throw PortScanner.Issue.invalidRange
            }
            selectedPorts.insert(integersIn: Int(first)..<(Int(last) + 1))
        }
        guard !selectedPorts.isEmpty else {
            throw PortScanner.Issue.invalidRange
        }
        ports = selectedPorts.map(UInt16.init)
    }
}

enum PortScanner {
    enum Issue: LocalizedError {
        case invalidHost, invalidRange, unresolvedHost, localNetworkDenied

        var errorDescription: String? {
            switch self {
            case .invalidHost: String(localized: "Enter a hostname or IP address.")
            case .invalidRange: String(localized: "Enter ports or ascending ranges from 1 to 65535, separated by commas.")
            case .unresolvedHost: String(localized: "Couldn’t resolve the hostname.")
            case .localNetworkDenied: String(localized: "Allow MacTern to access the local network in System Settings.")
            }
        }
    }

    struct OpenPort: Identifiable {
        let number: UInt16
        var id: UInt16 { number }
        var commonService: String? { Self.commonTCPServices[number] }

        private static let commonTCPServices: [UInt16: String] = [
            20: "FTP Data",
            21: "FTP",
            22: "SSH",
            23: "Telnet",
            25: "SMTP",
            53: "DNS",
            80: "HTTP",
            110: "POP3",
            143: "IMAP",
            389: "LDAP",
            443: "HTTPS",
            445: "SMB",
            465: "SMTPS",
            554: "RTSP",
            587: "SMTP Submission",
            631: "IPP",
            636: "LDAPS",
            853: "DNS over TLS",
            873: "rsync",
            993: "IMAPS",
            995: "POP3S",
            1080: "SOCKS",
            1433: "Microsoft SQL Server",
            1883: "MQTT",
            2049: "NFS",
            3306: "MySQL",
            3389: "RDP",
            5432: "PostgreSQL",
            5672: "AMQP",
            5900: "VNC",
            6379: "Redis",
            8080: "HTTP",
            8443: "HTTPS",
            8883: "MQTT over TLS",
            9200: "Elasticsearch",
            11211: "Memcached",
            27017: "MongoDB"
        ]
    }

    private struct ProbeResult: Sendable {
        let port: UInt16
        let isOpen: Bool
    }

    private static let concurrentProbes = 64
    private static let probeTimeout: Duration = .seconds(2)
    private static let networkQueue = DispatchQueue(label: "com.mactern.MacTern.port-scanner", qos: .utility)

    @MainActor
    static func scan(_ request: PortScanRequest, progress: (Int, [OpenPort]) -> Void) async throws {
        let clock = ContinuousClock()
        var lastUpdate = clock.now
        var completed = 0
        var openPorts: [UInt16] = []

        func publish() {
            progress(completed, openPorts.sorted().map { OpenPort(number: $0) })
        }
        func record(_ result: ProbeResult) {
            completed += 1
            if result.isOpen { openPorts.append(result.port) }
            let now = clock.now
            if now - lastUpdate >= .milliseconds(100) {
                lastUpdate = now
                publish()
            }
        }

        // Deliver the final results even when the scan was stopped partway through.
        defer { publish() }
        try await withThrowingTaskGroup(of: ProbeResult.self) { group in
            for (index, port) in request.ports.enumerated() {
                if index >= concurrentProbes, let result = try await group.next() {
                    record(result)
                }
                try Task.checkCancellation()
                group.addTask {
                    let isOpen = try await probe(request.host, on: port)
                    return ProbeResult(port: port, isOpen: isOpen)
                }
            }
            for try await result in group { record(result) }
        }
        try Task.checkCancellation()
    }

    private static func probe(_ host: NWEndpoint.Host, on port: UInt16) async throws -> Bool {
        try Task.checkCancellation()
        let connection = NWConnection(host: host, port: NWEndpoint.Port(integerLiteral: port), using: .tcp)
        let (results, continuation) = AsyncStream<Result<Bool, Issue>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready:
                continuation.yield(.success(true))
            case .waiting(let error), .failed(let error):
                if let path = connection?.currentPath, path.status == .unsatisfied,
                   path.unsatisfiedReason == .localNetworkDenied {
                    continuation.yield(.failure(.localNetworkDenied))
                } else if case .dns = error {
                    continuation.yield(.failure(.unresolvedHost))
                } else {
                    continuation.yield(.success(false))
                }
            case .cancelled:
                continuation.finish()
            default:
                break
            }
        }
        connection.start(queue: networkQueue)

        let timeout = Task {
            do { try await Task.sleep(for: probeTimeout) } catch { return }
            continuation.yield(.success(false))
        }
        defer {
            timeout.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.finish()
        }
        var iterator = results.makeAsyncIterator()
        let result = await iterator.next()
        try Task.checkCancellation()
        return try result?.get() ?? false
    }
}
