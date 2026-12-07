import Darwin
import Foundation

enum SSHAlgorithmCategory: String, CaseIterable, Identifiable, Sendable {
    case hostKey = "HostKeyAlgorithms"
    case cipher = "Ciphers"
    case exchange = "KexAlgorithms"
    case mac = "MACs"
    case userSignature = "PubkeyAcceptedAlgorithms"

    var id: Self { self }

    var title: String {
        switch self {
        case .hostKey: String(localized: "Host Key Algorithms")
        case .cipher: String(localized: "Ciphers")
        case .exchange: String(localized: "Key Exchange Algorithms")
        case .mac: String(localized: "Message Authentication (MAC)")
        case .userSignature: String(localized: "User Key Signature Algorithms")
        }
    }
}

struct SSHAlgorithms: Codable, Hashable, Sendable {
    // Prefer algorithms supported by older devices that offer stronger choices within the preset.
    static let legacyDevicePreset = Self(selections: [
        SSHAlgorithmCategory.hostKey.rawValue: ["ssh-rsa", "ssh-dss"],
        SSHAlgorithmCategory.cipher.rawValue: [
            "aes256-ctr", "aes192-ctr", "aes128-ctr", "aes256-cbc", "aes192-cbc", "aes128-cbc", "3des-cbc"
        ],
        SSHAlgorithmCategory.exchange.rawValue: [
            "diffie-hellman-group14-sha1", "diffie-hellman-group-exchange-sha1", "diffie-hellman-group1-sha1"
        ],
        SSHAlgorithmCategory.mac.rawValue: ["hmac-sha1-etm@openssh.com", "hmac-sha1", "hmac-sha1-96"],
        SSHAlgorithmCategory.userSignature.rawValue: ["ssh-rsa", "ssh-dss"]
    ])

    var selections: [String: [String]] = [:]

    subscript(_ category: SSHAlgorithmCategory) -> [String] {
        get { selections[category.rawValue] ?? [] }
        set { selections[category.rawValue] = newValue.isEmpty ? nil : newValue }
    }

    var options: [String] {
        SSHAlgorithmCategory.allCases.compactMap { category in
            let names = self[category]
            return names.isEmpty ? nil : "\(category.rawValue)=\(names.joined(separator: ","))"
        }
    }

    func keepingSupported(_ available: [SSHAlgorithmCategory: [String]]) -> Self {
        var filtered = Self()
        for category in SSHAlgorithmCategory.allCases {
            let supported = Set(available[category] ?? [])
            filtered[category] = self[category].filter(supported.contains)
        }
        return filtered
    }
}

actor SSHClientCapabilities {
    static let shared = SSHClientCapabilities()
    private var requests: [SSHClientMode: Task<[SSHAlgorithmCategory: [String]], Never>] = [:]

    func algorithms(for client: SSHClientMode) async -> [SSHAlgorithmCategory: [String]] {
        if let request = requests[client] { return await request.value }
        let request = Task { await Self.query(executable: client.ssh) }
        requests[client] = request
        let result = await request.value
        if result.values.allSatisfy(\.isEmpty) { requests[client] = nil }
        return result
    }

    private static func query(executable: String) async -> [SSHAlgorithmCategory: [String]] {
        await withTaskGroup(of: (SSHAlgorithmCategory, [String]).self) { group in
            for category in SSHAlgorithmCategory.allCases {
                group.addTask {
                    let output = try? await CommandRunner.run(executable, arguments: ["-Q", category.rawValue], timeout: 5)
                    let names = (try? output?.checkedText()) ?? ""
                    return (category, names.split(whereSeparator: \.isNewline).map(String.init))
                }
            }
            var results: [SSHAlgorithmCategory: [String]] = [:]
            for await (category, names) in group { results[category] = names }
            return results
        }
    }
}

enum SSHKeyType: String, CaseIterable, Identifiable {
    case ed25519, ecdsa256, ecdsa384, ecdsa521, rsa, mldsa44Ed25519

    static let experimentalHybrid = "ssh-mldsa44-ed25519@openssh.com"
    static let hybrid = "ssh-mldsa44-ed25519"

    var id: Self { self }

    var title: String {
        switch self {
        case .ed25519: "Ed25519"
        case .ecdsa256: "ECDSA P-256"
        case .ecdsa384: "ECDSA P-384"
        case .ecdsa521: "ECDSA P-521"
        case .rsa: "RSA 3072"
        case .mldsa44Ed25519: "ML-DSA-44 + Ed25519"
        }
    }

    private var name: String {
        switch self {
        case .ed25519: "ed25519"
        case .ecdsa256, .ecdsa384, .ecdsa521: "ecdsa"
        case .rsa: "rsa"
        case .mldsa44Ed25519: "mldsa44-ed25519"
        }
    }

    private var size: String? {
        switch self {
        case .ecdsa256: "256"
        case .ecdsa384: "384"
        case .ecdsa521: "521"
        case .rsa: "3072"
        case .ed25519, .mldsa44Ed25519: nil
        }
    }

    var suggestedFilename: String {
        "id_\(name)" + (name == "ecdsa" ? "_\(size ?? "")" : "")
    }

    func isAvailable(in signatures: [String]) -> Bool {
        switch self {
        case .ed25519: signatures.contains("ssh-ed25519")
        case .ecdsa256, .ecdsa384, .ecdsa521: signatures.contains("ecdsa-sha2-nistp\(size ?? "")")
        case .rsa: signatures.contains("rsa-sha2-512")
        case .mldsa44Ed25519: signatures.contains(Self.hybrid) || signatures.contains(Self.experimentalHybrid)
        }
    }

    func generate(using client: SSHClientMode, at destination: URL, passphrase: String) async throws -> String {
        let keygen = client.executable("ssh-keygen")
        guard FileManager.default.isExecutableFile(atPath: keygen) else {
            throw MacTernError(message: String(localized: "The selected OpenSSH client’s ssh-keygen is unavailable."))
        }
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("mactern-key-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: temporary) }
        let identity = temporary.appendingPathComponent("identity")
        var arguments = ["-u", "SSH_ASKPASS_REQUIRE", keygen, "-q", "-t", name, "-f", identity.path]
        if let size { arguments += ["-b", size] }
        let input = Data("\(passphrase)\n\(passphrase)\n".utf8)
        let result = try await CommandRunner.run("/usr/bin/env", arguments: arguments, input: .data(input))
        _ = try result.checkedText()
        try Task.checkCancellation()

        let privateKey = try Data(contentsOf: identity)
        let publicKey = try Data(contentsOf: identity.appendingPathExtension("pub"))
        guard let signature = String(decoding: publicKey, as: UTF8.self).split(separator: " ").first else {
            throw MacTernError(message: String(localized: "OpenSSH did not produce a usable public key."))
        }

        try Self.write(privateKey, to: destination, permissions: 0o600)
        do {
            try Self.write(publicKey, to: destination.appendingPathExtension("pub"), permissions: 0o644)
        } catch {
            try? files.removeItem(at: destination)
            throw error
        }
        return String(signature)
    }

    private static func write(_ data: Data, to url: URL, permissions: mode_t) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, permissions)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
        } catch {
            try? file.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
