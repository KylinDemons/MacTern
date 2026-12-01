import CryptoKit
import Darwin
import Foundation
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
    private let trusted: [SSHHostKey]
    private let approved: SSHHostKey?
    private let events: AsyncStream<SSHDiagnosticEvent>.Continuation

    // Only the inspection task prepares or reads these files, on either side of the ssh process.
    private var directory: URL?

    init(trusted: [SSHHostKey], approved: SSHHostKey?,
         events: AsyncStream<SSHDiagnosticEvent>.Continuation) {
        self.trusted = trusted
        self.approved = approved
        self.events = events
    }

    deinit {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func credential(_ request: SSHCredentialRequest) { events.yield(.credential(request)) }

    var arguments: [String] {
        // With -v, a detached control master keeps the diagnostics pipe open.
        var arguments = ["-o", "LogLevel=DEBUG2", "-o", "StrictHostKeyChecking=yes", "-o", "NoHostAuthenticationForProxyCommand=no",
                         "-o", "VerifyHostKeyDNS=no", "-o", "UpdateHostKeys=no", "-o", "FingerprintHash=sha256"]
        if let directory, let executable = Bundle.main.executablePath {
            func quote(_ path: String) -> String {
                "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            }
            let path = directory.path.replacingOccurrences(of: "%", with: "%%")
            arguments += ["-o", "KnownHostsCommand=\(quote(executable)) \(Self.helperArgument) \(quote(path)) %I %H %t %K"]
        }
        return arguments
    }

    func prepareHostKeys(in parent: URL, usingOpenSSHProvider: Bool) throws {
        if usingOpenSSHProvider {
            guard trusted.isEmpty, approved == nil else {
                throw MacTernError(message: String(localized: "This profile now uses a custom OpenSSH host key provider."))
            }
            return
        }
        let directory = parent.appendingPathComponent("k-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        self.directory = directory
        try JSONEncoder().encode(trusted).write(to: directory.appendingPathComponent("trusted"), options: .atomic)
        if let approved {
            try JSONEncoder().encode(approved).write(to: directory.appendingPathComponent("approved"), options: .atomic)
        }
    }

    func challenge(from output: CommandOutput) -> SSHHostKeyChallenge? {
        guard output.status != 0, let directory,
              let current = Self.read(SSHHostKey.self, in: directory, named: "candidate") else { return nil }
        let log = String(decoding: output.stderr, as: UTF8.self)
        if let expected = approved ?? trusted.first(where: { $0.destination == current.destination }),
           expected != current {
            return SSHHostKeyChallenge(current: current, previous: expected, changed: true)
        }
        let keyExchange = log.range(of: "debug1: Server host key:", options: .backwards)
            ?? log.range(of: "debug1: Server host certificate:", options: .backwards)
        // A jump host can authenticate before the destination's key exchange starts.
        guard approved == nil, let keyExchange else { return nil }
        let verification = log[keyExchange.upperBound...]
        guard verification.contains("Host key verification failed."),
              !verification.contains("REVOKED HOST KEY DETECTED"),
              !verification.contains("Authenticated to ") else { return nil }
        if verification.contains("Host key for \(current.destination) has changed and you have requested strict checking.") {
            return SSHHostKeyChallenge(current: current, previous: Self.offendingKey(in: verification, for: current.destination),
                                       changed: true)
        }
        guard verification.contains("is known for \(current.destination) and you have requested strict checking.") else { return nil }
        return SSHHostKeyChallenge(current: current, previous: nil, changed: false)
    }

    private static func offendingKey(in log: Substring, for destination: String) -> SSHHostKey? {
        for line in log.split(whereSeparator: \.isNewline) where line.hasPrefix("Offending ") {
            guard let location = line.range(of: " key in "), let colon = line.lastIndex(of: ":"),
                  location.upperBound < colon, let number = Int(line[line.index(after: colon)...]), number > 0 else { continue }
            let path = String(line[location.upperBound..<colon])
            guard path.hasPrefix("/"), let bytes = FileManager.default.contents(atPath: path), bytes.count <= 8_388_608 else {
                continue
            }
            let rows = String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            guard number <= rows.count else { continue }
            let parts = rows[number - 1].split(whereSeparator: \.isWhitespace)
            if parts.count >= 3, let key = SSHHostKey(destination: destination, type: String(parts[1]), key: String(parts[2])) {
                return key
            }
        }
        return nil
    }

    static func runHelperIfRequested(_ arguments: ArraySlice<String>) {
        guard arguments.first == helperArgument else { return }
        let args = Array(arguments)
        guard args.count == 6, SSHPasswordPrompt.isChildOfOpenSSH else { exit(EXIT_FAILURE) }
        let directory = URL(fileURLWithPath: args[1], isDirectory: true)
        let reason = args[2]
        let destination = args[3]
        let approved = read(SSHHostKey.self, in: directory, named: "approved")
        let trusted = read([SSHHostKey].self, in: directory, named: "trusted") ?? []
        let expected = approved.flatMap { $0.destination == destination ? $0 : nil }
            ?? trusted.first { $0.destination == destination }
        if reason == "ORDER" {
            if let expected { print(expected.knownHostsEntry) }
            exit(EXIT_SUCCESS)
        }
        // OpenSSH checks addresses separately when CheckHostIP is enabled.
        guard reason == "HOSTNAME" else { exit(EXIT_SUCCESS) }
        // Let OpenSSH validate signed host certificates using its configured CAs.
        if args[4].contains("-cert-") {
            exit(expected == nil && approved == nil ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        guard let key = SSHHostKey(destination: destination, type: args[4], key: args[5]) else { exit(EXIT_FAILURE) }
        do {
            try JSONEncoder().encode(key).write(to: directory.appendingPathComponent("candidate"), options: .atomic)
        } catch {
            exit(EXIT_FAILURE)
        }
        guard let expected else { exit(approved == nil ? EXIT_SUCCESS : EXIT_FAILURE) }
        guard expected == key else { exit(EXIT_FAILURE) }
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
