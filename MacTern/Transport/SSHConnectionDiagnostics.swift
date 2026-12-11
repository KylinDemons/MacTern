import CryptoKit
import Darwin
import Foundation
import Network
import os

struct SSHHostKey: Codable, Equatable, Sendable {
    let destination: String
    let type: String
    let publicKey: Data

    init?(destination: String, type: String, key: String) {
        guard !destination.isEmpty, !destination.contains(where: {
            $0.isWhitespace || $0.isNewline || ",*?!|".contains($0) || $0.asciiValue.map { $0 < 33 || $0 == 127 } == true
        }), !type.isEmpty, type.utf8.allSatisfy({
            (45...46).contains($0) || (48...57).contains($0) || (64...90).contains($0)
                || (97...122).contains($0) || $0 == 95
        }), let data = Data(base64Encoded: key), !data.isEmpty else { return nil }
        self.destination = destination
        self.type = type
        publicKey = data
    }

    var sha256: String {
        "SHA256:" + Data(SHA256.hash(data: publicKey)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    var md5: String {
        "MD5:" + Insecure.MD5.hash(data: publicKey).map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    fileprivate var knownHostsEntry: String { "\(destination) \(type) \(publicKey.base64EncodedString())" }

    fileprivate static func presentedHostKey(destination: String, type: String, key: String) -> SSHHostKey? {
        guard let presented = SSHHostKey(destination: destination, type: type, key: key) else { return nil }
        let suffix = "-cert-v01@openssh.com"
        let hybridCertificate = SSHKeyType.hybrid + "-cert"
        guard type.hasSuffix(suffix) || type == hybridCertificate else { return presented }

        // Pin the certificate's public key. OpenSSH uses it when no host CA is configured.
        let baseType = type == hybridCertificate ? SSHKeyType.hybrid : String(type.dropLast(suffix.count))
        let fieldCount: Int
        let keyType: String
        switch baseType {
        case "ssh-ed25519": (keyType, fieldCount) = (baseType, 1)
        case "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            (keyType, fieldCount) = (baseType, 2)
        case "ssh-dss": (keyType, fieldCount) = (baseType, 4)
        case SSHKeyType.hybrid:
            (keyType, fieldCount) = (type == hybridCertificate ? SSHKeyType.hybrid : SSHKeyType.experimentalHybrid, 1)
        case "sk-ssh-ed25519": (keyType, fieldCount) = (baseType + "@openssh.com", 2)
        case "sk-ecdsa-sha2-nistp256": (keyType, fieldCount) = (baseType + "@openssh.com", 3)
        default: return nil
        }
        let certificate = presented.publicKey
        var offset = 0
        func readField() -> Data.SubSequence? {
            guard certificate.count - offset >= 4 else { return nil }
            let length = certificate[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard length <= certificate.count - offset else { return nil }
            defer { offset += length }
            return certificate[offset..<(offset + length)]
        }
        guard let encodedType = readField(), encodedType.elementsEqual(type.utf8), readField() != nil else { return nil }
        let fieldsStart = offset
        for _ in 0..<fieldCount {
            guard readField() != nil else { return nil }
        }
        var length = UInt32(keyType.utf8.count).bigEndian
        var plainKey = withUnsafeBytes(of: &length) { Data($0) }
        plainKey.append(contentsOf: keyType.utf8)
        plainKey.append(contentsOf: certificate[fieldsStart..<offset])
        return SSHHostKey(destination: destination, type: keyType, key: plainKey.base64EncodedString())
    }
}

struct SSHHostKeyChallenge: Sendable {
    let current: SSHHostKey
    let previous: SSHHostKey?
    let changed: Bool
}

final class SSHCredentialRequest: Identifiable, Sendable {
    let id = UUID()
    let prompt: String
    let visible: Bool
    private let response: OSAllocatedUnfairLock<(@Sendable (Data?) -> Void)?>

    init(prompt: String, visible: Bool, respond: @escaping @Sendable (Data?) -> Void) {
        self.prompt = prompt
        self.visible = visible
        response = OSAllocatedUnfairLock(initialState: respond)
    }

    deinit { complete(with: nil) }

    func complete(with value: Data?) {
        let respond = response.withLock { action in
            let respond = action
            action = nil
            return respond
        }
        respond?(value)
    }
}

enum SSHDiagnosticEvent: Sendable {
    case log(String)
    case credential(SSHCredentialRequest)
}

final class SSHDiagnosticAttempt: @unchecked Sendable {
    private static let helperArgument = "--ssh-host-key-check"
    private let trustPolicy: SSHHostTrustPolicy
    private let approved: SSHHostKey?
    private let events: AsyncStream<SSHDiagnosticEvent>.Continuation

    // Only the inspection task prepares or reads these files, on either side of the ssh process.
    private var directory: URL?

    init(trustPolicy: SSHHostTrustPolicy, approved: SSHHostKey?,
         events: AsyncStream<SSHDiagnosticEvent>.Continuation) {
        self.trustPolicy = trustPolicy
        self.approved = approved
        self.events = events
    }

    deinit {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func credential(_ request: SSHCredentialRequest) { events.yield(.credential(request)) }

    func log(_ message: String) { events.yield(.log(message)) }

    @available(macOS 15, *)
    static func localNetworkBlocked(in log: String) async -> Bool {
        let prefix = "debug1: connect to address "
        let endpoints = Set(log.split(whereSeparator: \.isNewline).compactMap { line -> NWEndpoint? in
            guard line.hasPrefix(prefix) else { return nil }
            let fields = line.dropFirst(prefix.count).split(separator: " ", maxSplits: 3)
            guard fields.count == 4, fields[1] == "port", fields[2].hasSuffix(":"),
                  let port = UInt16(fields[2].dropLast()), port != 0 else { return nil }
            let host = NWEndpoint.Host(String(fields[0]))
            switch host {
            case .ipv4, .ipv6:
                return .hostPort(host: host, port: NWEndpoint.Port(integerLiteral: port))
            default:
                return nil
            }
        })
        return await withTaskGroup(of: Bool.self) { group in
            for endpoint in endpoints {
                group.addTask { await LocalNetworkPermission.isBlocked(endpoint) }
            }
            for await blocked in group where blocked {
                group.cancelAll()
                return true
            }
            return false
        }
    }

    func connectionArguments(in parent: URL, client: SSHClientMode) throws -> [String] {
        guard let executable = Bundle.main.executablePath else {
            throw MacTernError(message: String(localized: "Could not prepare SSH host key verification."))
        }
        let directory = parent.appendingPathComponent("k-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        self.directory = directory
        try JSONEncoder().encode(trustPolicy).write(to: directory.appendingPathComponent("trust"), options: .atomic)
        if let approved {
            try JSONEncoder().encode(approved).write(to: directory.appendingPathComponent("approved"), options: .atomic)
        }

        func quote(_ path: String) -> String {
            "\"" + path.replacingOccurrences(of: "%", with: "%%")
                .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        // CLI options take precedence over trust settings from ssh_config.
        let appleOptions = client == .system ? ["-o", "NoHostAuthenticationForProxyCommand=no"] : []
        return ["-o", "LogLevel=DEBUG2", "-o", "StrictHostKeyChecking=yes",
                "-o", "NoHostAuthenticationForLocalhost=no",
                "-o", "UserKnownHostsFile=none", "-o", "GlobalKnownHostsFile=none", "-o", "CheckHostIP=no",
                "-o", "VerifyHostKeyDNS=no", "-o", "UpdateHostKeys=no", "-o", "FingerprintHash=sha256",
                "-o", "KnownHostsCommand=\(quote(executable)) \(Self.helperArgument) \(quote(directory.path)) %I %H %t %K"]
            + appleOptions
    }

    func challenge(from output: CommandOutput) -> SSHHostKeyChallenge? {
        guard output.status != 0, let directory,
              let current = Self.read(SSHHostKey.self, in: directory, named: "candidate") else { return nil }
        let expected = approved ?? trustPolicy.keys.first { $0.destination == current.destination }
        guard expected != current else { return nil }
        return SSHHostKeyChallenge(current: current, previous: expected, changed: expected != nil)
    }

    static func runHelperIfRequested(_ arguments: ArraySlice<String>) {
        guard arguments.first == helperArgument else { return }
        let args = Array(arguments)
        guard args.count == 6, SSHPasswordPrompt.isChildOfOpenSSH else { exit(EXIT_FAILURE) }
        let directory = URL(fileURLWithPath: args[1], isDirectory: true)
        let reason = args[2]
        let destination = args[3]
        let approved = read(SSHHostKey.self, in: directory, named: "approved")
        guard let trustPolicy = read(SSHHostTrustPolicy.self, in: directory, named: "trust") else {
            exit(EXIT_FAILURE)
        }
        let expected = approved.flatMap { $0.destination == destination ? $0 : nil }
            ?? trustPolicy.keys.first { $0.destination == destination }
        if reason == "ORDER" {
            if let expected { print(expected.knownHostsEntry) }
            exit(EXIT_SUCCESS)
        }
        guard reason == "HOSTNAME" else { exit(EXIT_SUCCESS) }
        guard let key = SSHHostKey.presentedHostKey(destination: destination, type: args[4], key: args[5]) else {
            exit(EXIT_FAILURE)
        }
        do {
            try JSONEncoder().encode(key).write(to: directory.appendingPathComponent("candidate"), options: .atomic)
        } catch {
            exit(EXIT_FAILURE)
        }
        // OpenSSH stops before user authentication when the helper rejects a key.
        guard let expected, expected == key else { exit(EXIT_FAILURE) }
        print(expected.knownHostsEntry)
        exit(EXIT_SUCCESS)
    }

    func verifiedApprovedKey() -> Bool {
        guard let approved, let directory,
              let current = Self.read(SSHHostKey.self, in: directory, named: "candidate") else { return false }
        return current == approved
    }

    private static func read<T: Decodable>(_ type: T.Type, in directory: URL, named name: String) -> T? {
        guard let bytes = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: bytes)
    }
}
