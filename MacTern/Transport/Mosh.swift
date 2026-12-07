import Darwin
import Foundation

enum SSHTerminalTransport: String, Codable, CaseIterable, Identifiable {
    case ssh, mosh

    var id: Self { self }
    var title: String { self == .ssh ? "SSH" : "Mosh" }
}

struct MoshSettings: Codable, Hashable, Sendable {
    enum Prediction: String, Codable, CaseIterable, Identifiable {
        case adaptive, always, never

        var id: Self { self }

        var title: String {
            switch self {
            case .adaptive: String(localized: "Adaptive")
            case .always: String(localized: "Always")
            case .never: String(localized: "Never")
            }
        }
    }

    var prediction = Prediction.adaptive
    var udpHost = ""
    var udpPorts = ""

    var validationMessage: String? {
        if !udpHost.isEmpty, udpHost.hasPrefix("-") || udpHost.unicodeScalars.contains(where: {
            !CharacterSet.alphanumerics.contains($0) && !".-_:%".unicodeScalars.contains($0)
        }) {
            return String(localized: "Enter a hostname or IP address for Mosh UDP.")
        }
        if !udpPorts.isEmpty {
            let fields = udpPorts.split(separator: ":", omittingEmptySubsequences: false)
            let ports = fields.compactMap { UInt16($0) }
            guard (1...2).contains(fields.count), ports.count == fields.count,
                  fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let first = ports.first, let last = ports.last, first > 0, first <= last else {
                return String(localized: "Enter a Mosh UDP port or a port range such as 60000:61000.")
            }
        }
        return nil
    }
}

struct MoshInvocation: Sendable {
    let executable: String
    let arguments: [String]
    private let key: String
    private let prediction: MoshSettings.Prediction

    func environment(_ base: [String: String]) -> [String: String] {
        var environment = base
        environment["MOSH_KEY"] = key
        environment["MOSH_PREDICTION_DISPLAY"] = prediction.rawValue
        environment["TERM"] = "xterm-256color"
        environment["LC_ALL"] = "en_US.UTF-8"
        return environment
    }

    static func prepare(for host: HostProfile, via ssh: OpenSSH) async throws -> Self {
        if let issue = host.mosh.validationMessage { throw MacTernError(message: issue) }
        let executable = RemoteShellRuntime.helper("mosh-client")
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw MacTernError(message: String(localized: "The bundled Mosh client is unavailable."))
        }
        let settings = host.mosh
        let configuredAddress: String?
        if settings.udpHost.isEmpty {
            let info = await ssh.controlConnectionInfo(for: host)
            configuredAddress = info.flatMap(tcpPeer(in:))
        } else {
            configuredAddress = await Task.detached {
                resolveUDPHost(settings.udpHost, family: host.effectiveSSHAddressFamily)
            }.value
            guard configuredAddress != nil else {
                throw MacTernError(message: String(localized: "Could not resolve the Mosh UDP host for this connection."))
            }
        }
        try Task.checkCancellation()

        // The channel uses the authenticated SSH master. Never print its output, which contains MOSH_KEY.
        let marker = "MACTERN_MOSH_\(UUID().uuidString)"
        let ports = settings.udpPorts.isEmpty ? "" : " -p \(settings.udpPorts)"
        let command = "sh -c 'command -v mosh-server >/dev/null 2>&1 || exit 127; "
            + "printf \"\\n\(marker) %s\\n\" \"$SSH_CONNECTION\"; "
            + "exec mosh-server new -c 256 -l LANG=en_US.UTF-8\(ports)'"
        let invocation = try ssh.commandInvocation(on: host, command: command)
        let result = try await CommandRunner.run(invocation.executable, arguments: invocation.arguments, timeout: 15,
                                                 outputLimit: 65_536, sshInvocation: invocation)
        if result.status == 127 {
            throw MacTernError(message: String(localized: "Install mosh-server on the SSH host and make it available in its PATH."))
        }

        let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
        let replies = lines.filter { $0.hasPrefix("MOSH CONNECT ") }
        guard result.status == 0, replies.count == 1, let reply = replies.first else { throw startupError }
        let fields = reply.split(separator: " ")
        guard fields.count == 4, let port = UInt16(fields[2]), port > 0,
              fields[3].utf8.count == 22, Data(base64Encoded: String(fields[3]) + "==")?.count == 16 else {
            throw startupError
        }

        let serverAddress = lines.first { $0.hasPrefix(marker + " ") }?
            .split(separator: " ").dropFirst(3).first.map(String.init)
        guard let address = configuredAddress ?? serverAddress, isIPAddress(address) else {
            throw MacTernError(message: String(localized: "Could not find the Mosh server’s UDP address. Set a Mosh UDP host in Edit Connection."))
        }
        return Self(executable: executable, arguments: [address, String(port)], key: String(fields[3]),
                    prediction: settings.prediction)
    }

    private static var startupError: MacTernError {
        MacTernError(message: String(localized: "Mosh could not start on the SSH host. Check its UTF-8 locale and UDP port settings."))
    }

    private static func tcpPeer(in info: String) -> String? {
        for line in info.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 4, fields[0] == "tcp", fields[2] == "->",
                  let separator = fields[3].lastIndex(of: ":") else { continue }
            let address = String(fields[3][..<separator])
            if isIPAddress(address) { return address }
        }
        return nil
    }

    private static func isIPAddress(_ value: String) -> Bool {
        let address = String(value.prefix { $0 != "%" })
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, address, &v4) == 1 || inet_pton(AF_INET6, address, &v6) == 1
    }

    private static func resolveUDPHost(_ host: String, family: SSHAddressFamily) -> String? {
        var hints = addrinfo()
        hints.ai_family = family == .automatic ? AF_UNSPEC : family == .ipv4 ? AF_INET : AF_INET6
        hints.ai_socktype = SOCK_DGRAM
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &results) == 0, let results else { return nil }
        defer { freeaddrinfo(results) }
        var address = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let first = results.pointee
        guard getnameinfo(first.ai_addr, first.ai_addrlen, &address, socklen_t(address.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        return String(cString: address)
    }
}
