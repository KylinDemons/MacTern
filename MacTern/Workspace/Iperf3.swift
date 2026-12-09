import Foundation

enum Iperf3 {
    enum Transport: String, CaseIterable {
        case tcp = "TCP"
        case udp = "UDP"
    }

    enum Direction: CaseIterable {
        case upload, download

        var title: LocalizedStringResource {
            switch self {
            case .upload: "Upload"
            case .download: "Download"
            }
        }
    }

    struct Client {
        let host: String
        let port: Int
        let direction: Direction
        let duration: Int
        let streams: Int
        let udpBitsPerSecond: UInt64?

        var transport: Transport { udpBitsPerSecond == nil ? .tcp : .udp }

        var endpoint: String {
            let address = host.contains(":") ? "[\(host)]" : host
            return "\(address):\(port)"
        }
    }

    enum Request {
        case client(Client)
        case server(port: Int, bindAddress: String?)

        var arguments: [String] {
            switch self {
            case .client(let test):
                var arguments = ["--client", test.host, "--port", String(test.port), "--time", String(test.duration),
                                 "--parallel", String(test.streams), "--interval", "1", "--connect-timeout", "5000",
                                 "--json-stream", "--forceflush"]
                if test.direction == .download { arguments.append("--reverse") }
                if let bitrate = test.udpBitsPerSecond { arguments += ["--udp", "--bitrate", String(bitrate)] }
                return arguments
            case .server(let port, let bindAddress):
                var arguments = ["--server", "--port", String(port), "--forceflush"]
                if let bindAddress { arguments += ["--bind", bindAddress] }
                return arguments
            }
        }

        var timeout: TimeInterval? {
            if case .client(let test) = self { return TimeInterval(test.duration + 15) }
            return nil
        }
    }

    enum Line: Sendable {
        case standardOutput(String)
        case standardError(String)
    }

    struct Interval: Decodable, Identifiable {
        let end: Double
        let bitsPerSecond: Double
        let omitted: Bool

        var id: Double { end }
        var megabitsPerSecond: Double { bitsPerSecond / 1_000_000 }

        private enum CodingKeys: String, CodingKey {
            case end, omitted
            case bitsPerSecond = "bits_per_second"
        }
    }

    struct Statistics: Decodable {
        let bytes: Int64
        let bitsPerSecond: Double
        let retransmits: Int?
        let jitterMilliseconds: Double?
        let lostPercent: Double?
        let lostPackets: Int?
        let packets: Int?

        private enum CodingKeys: String, CodingKey {
            case bytes, retransmits, packets
            case bitsPerSecond = "bits_per_second"
            case jitterMilliseconds = "jitter_ms"
            case lostPercent = "lost_percent"
            case lostPackets = "lost_packets"
        }
    }

    struct Summary: Decodable {
        let sent: Statistics
        let received: Statistics

        private enum CodingKeys: String, CodingKey {
            case sent = "sum_sent"
            case received = "sum_received"
        }
    }

    enum Event: Decodable {
        case interval(Interval)
        case end(Summary)
        case error(String)
        case other

        private enum CodingKeys: CodingKey { case event, data }
        private struct IntervalData: Decodable { let sum: Interval }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            switch try fields.decode(String.self, forKey: .event) {
            case "interval": self = .interval(try fields.decode(IntervalData.self, forKey: .data).sum)
            case "end": self = .end(try fields.decode(Summary.self, forKey: .data))
            case "error": self = .error(try fields.decode(String.self, forKey: .data))
            default: self = .other
            }
        }
    }

    static func address(_ input: String) throws -> String {
        var address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("["), address.hasSuffix("]") {
            address = String(address.dropFirst().dropLast())
        }
        guard !address.isEmpty, !address.hasPrefix("-"),
              !address.contains(where: { $0.isWhitespace || "/[]".contains($0) }) else {
            throw MacTernError(message: String(localized: "Enter a hostname or IP address. Set the port separately."))
        }
        return address
    }

    @MainActor
    static func run(_ request: Request, receive: (Line) -> Void) async throws -> CommandOutput {
        let executable = RemoteShellRuntime.helper("iperf3")
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw MacTernError(message: String(localized: "The bundled iperf3 executable is unavailable."))
        }
        let (lines, continuation) = AsyncStream<Line>.makeStream(bufferingPolicy: .bufferingNewest(512))
        async let command = execute(executable, request: request, lines: continuation)
        for await line in lines {
            try Task.checkCancellation()
            receive(line)
        }
        try Task.checkCancellation()
        let output = try await command
        try Task.checkCancellation()
        return output
    }

    private static func execute(_ executable: String, request: Request, lines: AsyncStream<Line>.Continuation) async throws -> CommandOutput {
        defer { lines.finish() }
        return try await CommandRunner.run(executable, arguments: request.arguments, timeout: request.timeout,
                                           stderrLine: { lines.yield(.standardError($0)) },
                                           stdoutTailLimit: 65_536, stdoutLine: { lines.yield(.standardOutput($0)) })
    }
}
