import Darwin
import Foundation

struct STUNEndpoint: Equatable, Sendable {
    let address: UInt32
    let port: UInt16

    init(address: UInt32, port: UInt16) {
        self.address = address
        self.port = port
    }

    init(_ socketAddress: sockaddr_in) {
        self.init(address: UInt32(bigEndian: socketAddress.sin_addr.s_addr), port: UInt16(bigEndian: socketAddress.sin_port))
    }

    var ip: String {
        [24, 16, 8, 0].map { String((address >> $0) & 0xff) }.joined(separator: ".")
    }

    var description: String { "\(ip):\(port)" }
    var isUnicast: Bool { (1...223).contains(address >> 24) && port != 0 }

    func withAddress(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int) -> Int {
        let length = MemoryLayout<sockaddr_in>.size
        var socketAddress = sockaddr_in(sin_len: UInt8(length), sin_family: sa_family_t(AF_INET),
                                        sin_port: port.bigEndian, sin_addr: in_addr(s_addr: address.bigEndian),
                                        sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        return withUnsafePointer(to: &socketAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(length)) }
        }
    }

    static func resolve(host: String, port: UInt16) throws -> [Self] {
        var hints = addrinfo(ai_flags: AI_NUMERICSERV, ai_family: AF_INET, ai_socktype: SOCK_DGRAM,
                             ai_protocol: IPPROTO_UDP, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let result else {
            try Task.checkCancellation()
            throw NATDetector.Issue.noIPv4Address
        }
        defer { freeaddrinfo(result) }
        try Task.checkCancellation()

        var endpoints: [Self] = []
        var next: UnsafeMutablePointer<addrinfo>? = result
        while let entry = next {
            next = entry.pointee.ai_next
            guard let address = entry.pointee.ai_addr, entry.pointee.ai_addrlen == MemoryLayout<sockaddr_in>.size else { continue }
            let endpoint = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { Self($0.pointee) }
            if endpoint.isUnicast, !endpoints.contains(endpoint) { endpoints.append(endpoint) }
        }
        guard !endpoints.isEmpty else { throw NATDetector.Issue.noIPv4Address }
        return endpoints
    }
}

struct STUNRequest {
    enum Change: UInt32 {
        case none = 0, port = 2, addressAndPort = 6
    }

    enum Reply {
        case binding(mapped: STUNEndpoint, alternate: STUNEndpoint?)
        case error(Int)
    }

    private static let cookie: [UInt8] = [0x21, 0x12, 0xa4, 0x42]
    private static let cookieValue: UInt32 = 0x2112a442
    private let transaction: [UInt8]
    private let mode: NATDetectionProtocol
    private let change: Change

    init(mode: NATDetectionProtocol, change: Change) {
        self.mode = mode
        self.change = change
        var generator = SystemRandomNumberGenerator()
        switch mode {
        case .rfc3489:
            var identifier: [UInt8]
            repeat {
                identifier = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
            } while identifier.starts(with: Self.cookie)
            transaction = identifier
        case .rfc5780:
            transaction = Self.cookie + (0..<12).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
    }

    var bytes: [UInt8] {
        let length: UInt8 = change == .none ? 0 : 8
        let header: [UInt8] = [0, 1, 0, length] + transaction
        return change == .none ? header : header + [0, 3, 0, 4, 0, 0, 0, UInt8(change.rawValue)]
    }

    func reply(in bytes: ArraySlice<UInt8>, allowLegacyMapping: Bool) -> Reply? {
        guard bytes.count >= 20, bytes[4..<20].elementsEqual(transaction) else { return nil }
        let type = word(bytes, at: 0)
        let length = word(bytes, at: 2)
        guard type == 0x0101 || type == 0x0111, length.isMultiple(of: 4), bytes.count == 20 + length else { return nil }

        var mapped: STUNEndpoint?
        var legacyMapping: STUNEndpoint?
        var alternate: STUNEndpoint?
        var errorCode: Int?
        var offset = 20
        while offset + 4 <= bytes.count {
            let attribute = word(bytes, at: offset)
            let size = word(bytes, at: offset + 2)
            let value = offset + 4
            offset = value + ((size + 3) & ~3)
            guard offset <= bytes.count else { return nil }

            switch (mode, attribute) {
            case (.rfc3489, 0x0001), (.rfc5780, 0x0020):
                if mapped == nil { mapped = endpoint(bytes, at: value, size: size, xored: mode == .rfc5780) }
            case (.rfc5780, 0x0001) where allowLegacyMapping:
                if legacyMapping == nil { legacyMapping = endpoint(bytes, at: value, size: size) }
            case (.rfc3489, 0x0005), (.rfc5780, 0x802c):
                if alternate == nil { alternate = endpoint(bytes, at: value, size: size) }
            case (_, 0x0009) where size >= 4:
                errorCode = Int(bytes[value + 2] & 7) * 100 + Int(bytes[value + 3])
            default:
                break
            }
        }
        if type == 0x0111 { return errorCode.map(Reply.error) }
        if let mapped { return .binding(mapped: mapped, alternate: alternate) }
        return legacyMapping.map { .binding(mapped: $0, alternate: nil) }
    }

    private func word(_ bytes: ArraySlice<UInt8>, at offset: Int) -> Int {
        Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }

    private func endpoint(_ bytes: ArraySlice<UInt8>, at offset: Int, size: Int, xored: Bool = false) -> STUNEndpoint? {
        guard size == 8, bytes[offset + 1] == 1 else { return nil }
        let port = UInt16(word(bytes, at: offset + 2))
        let ip = (UInt32(word(bytes, at: offset + 4)) << 16) | UInt32(word(bytes, at: offset + 6))
        let endpoint = xored ? STUNEndpoint(address: ip ^ Self.cookieValue, port: port ^ UInt16(Self.cookieValue >> 16))
                            : STUNEndpoint(address: ip, port: port)
        return endpoint.isUnicast ? endpoint : nil
    }
}

final class STUNSocket {
    struct Binding {
        let mapped: STUNEndpoint
        let alternate: STUNEndpoint?
        let latency: Duration
    }

    private let descriptor: Int32
    let local: STUNEndpoint
    let mode: NATDetectionProtocol

    init(destination: STUNEndpoint, mode: NATDetectionProtocol) throws {
        self.mode = mode
        // A temporary connected socket asks the kernel which IPv4 source the route uses.
        // The test socket stays unconnected so alternate-source replies can reach it.
        let route = try Self.openSocket()
        defer { close(route) }
        guard destination.withAddress({ Int(connect(route, $0, $1)) }) == 0 else { throw NATDetector.Issue.socket(errno) }
        let source = try Self.localEndpoint(route)

        let descriptor = try Self.openSocket()
        do {
            let bindAddress = STUNEndpoint(address: source.address, port: 0)
            guard bindAddress.withAddress({ Int(bind(descriptor, $0, $1)) }) == 0 else { throw NATDetector.Issue.socket(errno) }
            local = try Self.localEndpoint(descriptor)
        } catch {
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    func binding(to destination: STUNEndpoint, change: STUNRequest.Change = .none,
                 expecting expectedSource: STUNEndpoint? = nil, allowLegacyMapping: Bool = false) throws -> Binding? {
        let request = STUNRequest(mode: mode, change: change)
        let bytes = request.bytes
        let expectedSource = expectedSource ?? destination
        let clock = ContinuousClock()
        var unexpectedSource = false
        var reply = [UInt8](repeating: 0, count: 65_536)

        for timeout in [500, 1_000, 2_000] {
            try Task.checkCancellation()
            let sentAt = clock.now
            let sent = bytes.withUnsafeBytes { buffer in
                destination.withAddress { sendto(descriptor, buffer.baseAddress, buffer.count, 0, $0, $1) }
            }
            guard sent == bytes.count else { throw NATDetector.Issue.socket(errno) }
            let deadline = sentAt + .milliseconds(timeout)

            while clock.now < deadline {
                try Task.checkCancellation()
                var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let remaining = clock.now.duration(to: deadline).components
                let milliseconds = remaining.seconds * 1_000 + remaining.attoseconds / 1_000_000_000_000_000
                let ready = poll(&pollDescriptor, 1, Int32(max(0, min(milliseconds + 1, 100))))
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { throw NATDetector.Issue.socket(errno) }
                guard pollDescriptor.revents & Int16(POLLIN) != 0 else { throw NATDetector.Issue.socket(EIO) }

                var source = sockaddr_in()
                var sourceLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &source) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(descriptor, &reply, reply.count, MSG_DONTWAIT, $0, &sourceLength)
                    }
                }
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count >= 0 else { throw NATDetector.Issue.socket(errno) }
                guard let message = request.reply(in: reply.prefix(count), allowLegacyMapping: allowLegacyMapping) else { continue }
                let actualSource = STUNEndpoint(source)
                switch message {
                case .error(let code) where actualSource == destination || actualSource == expectedSource:
                    throw NATDetector.Issue.serverRejected(code)
                case .binding(let mapped, let alternate) where actualSource == expectedSource:
                    return Binding(mapped: mapped, alternate: alternate, latency: sentAt.duration(to: clock.now))
                case .binding:
                    unexpectedSource = true
                case .error:
                    break
                }
            }
        }
        if unexpectedSource { throw NATDetector.Issue.unexpectedReplySource }
        return nil
    }

    private static func openSocket() throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw NATDetector.Issue.socket(errno) }
        return descriptor
    }

    private static func localEndpoint(_ descriptor: Int32) throws -> STUNEndpoint {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard result == 0 else { throw NATDetector.Issue.socket(errno) }
        return STUNEndpoint(address)
    }
}
