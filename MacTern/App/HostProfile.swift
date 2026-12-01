import Foundation
import Network
import Observation

enum HostKind: String, Codable {
    case local, ssh, telnet, serial

    var title: String {
        switch self {
        case .local: String(localized: "Local")
        case .ssh: "SSH"
        case .telnet: "Telnet"
        case .serial: String(localized: "Serial")
        }
    }

    var icon: String {
        switch self {
        case .local: "laptopcomputer"
        case .ssh: "server.rack"
        case .telnet: "network"
        case .serial: "cable.connector"
        }
    }
}

struct SSHAuthentication: Codable, Hashable {
    enum Method: String, Codable, CaseIterable, Identifiable {
        case password, privateKey, certificate, keyboardInteractive, askEveryTime

        var id: Self { self }

        var title: String {
            switch self {
            case .password: String(localized: "Password")
            case .privateKey: String(localized: "Private Key")
            case .certificate: String(localized: "Login Credential (SSH Certificate)")
            case .keyboardInteractive: String(localized: "Keyboard-Interactive")
            case .askEveryTime: String(localized: "Ask Every Time")
            }
        }

        var usesIdentityFile: Bool {
            self == .privateKey || self == .certificate
        }
    }

    enum PromptOrder: String, Codable, CaseIterable, Identifiable {
        case interactiveFirst, passwordFirst

        var id: Self { self }

        var title: String {
            switch self {
            case .interactiveFirst: String(localized: "Interactive, then password")
            case .passwordFirst: String(localized: "Password, then interactive")
            }
        }
    }

    var method: Method = .password
    var promptOrder: PromptOrder = .interactiveFirst
    var certificatePath = ""
    var passwordID: UUID?
    var passwordRevision: UUID?
}

enum SSHX11Mode: String, Codable, CaseIterable, Identifiable {
    case automatic, untrusted, trusted

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .untrusted: String(localized: "Untrusted (−X)")
        case .trusted: String(localized: "Trusted (−Y)")
        }
    }
}

enum SerialParity: String, Codable, CaseIterable {
    case none, even, odd

    var title: String {
        switch self {
        case .none: String(localized: "None")
        case .even: String(localized: "Even")
        case .odd: String(localized: "Odd")
        }
    }
}

struct SerialSettings: Codable, Hashable {
    static let rates = [1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400]

    var device = ""
    var baud = 9600
    var dataBits = 8
    var parity = SerialParity.none
    var stopBits = 1
    var hardwareFlow = false

    var summary: String {
        let framing = "\(dataBits)\(parity.rawValue.prefix(1).uppercased())\(stopBits)"
        return String(localized: "\(baud) baud · \(framing)")
    }

    var isValid: Bool {
        device.hasPrefix("/dev/cu.") && hasValidLineSettings
    }

    var hasValidLineSettings: Bool {
        device.hasPrefix("/dev/") && !device.dropFirst("/dev/".count).contains("/") && !device.contains("\u{0}")
            && Self.rates.contains(baud) && [7, 8].contains(dataBits) && [1, 2].contains(stopBits)
    }
}

enum SSHJumpHop: Codable, Hashable {
    case profile(UUID)
    case legacy(String)

    var legacyValue: String? {
        if case .legacy(let value) = self { return value }
        return nil
    }
}

struct HostProfile: Identifiable, Codable, Hashable {
    static let defaultTelnetPort = 23

    var id = UUID()
    var name = ""
    var kind: HostKind = .ssh
    var address = ""
    var user = ""
    var port: Int?
    var jumpChain: [SSHJumpHop] = []
    var identityPath = ""
    var sshAuthentication: SSHAuthentication?
    var sshX11Mode: SSHX11Mode?
    var serial = SerialSettings()
    private(set) var jumpProfiles: [UUID: HostProfile] = [:]

    static let local = HostProfile(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        name: String(localized: "This Mac"),
        kind: .local
    )

    var telnetPort: Int { port ?? Self.defaultTelnetPort }
    var authentication: SSHAuthentication { sshAuthentication ?? SSHAuthentication() }
    var sshPasswordID: UUID? {
        guard kind == .ssh, authentication.method == .password else { return nil }
        return authentication.passwordID
    }

    func hasSameSSHTarget(as other: Self) -> Bool {
        kind == .ssh && other.kind == .ssh && address == other.address && user == other.user
            && port == other.port && jumpChain == other.jumpChain
    }

    func resolvingJumpProfiles(in profiles: [HostProfile]) -> Self {
        var host = self
        host.jumpProfiles = [:]
        for case .profile(let id) in jumpChain where id != self.id {
            guard var hop = profiles.first(where: { $0.id == id && $0.kind == .ssh }) else { continue }
            // The destination's ordered chain supplies the route for each hop.
            hop.jumpChain = []
            hop.jumpProfiles = [:]
            host.jumpProfiles[id] = hop
        }
        return host
    }

    func name(for hop: SSHJumpHop) -> String {
        switch hop {
        case .profile(let id): jumpProfiles[id]?.name ?? String(localized: "Unavailable SSH connection")
        case .legacy(let value): value
        }
    }

    var endpoint: String {
        switch kind {
        case .local:
            return Host.current().localizedName ?? String(localized: "Local shell")
        case .ssh:
            let peer = user.isEmpty ? address : "\(user)@\(address)"
            return port.map { String(localized: "\(peer) · port \(String($0))") } ?? peer
        case .telnet:
            return String(localized: "\(address) · port \(telnetPort)")
        case .serial:
            return "\(URL(fileURLWithPath: serial.device).lastPathComponent) · \(serial.summary)"
        }
    }

    var connectionSummaryFields: [(label: String, value: String)] {
        let fields: [(label: String, value: String)]
        switch kind {
        case .local:
            return []
        case .ssh:
            let inherited = String(localized: "From SSH config")
            fields = [
                (String(localized: "Host"), address),
                (String(localized: "Port"), port.map(String.init) ?? inherited),
                (String(localized: "User"), user.isEmpty ? inherited : user)
            ]
        case .telnet:
            fields = [
                (String(localized: "Host"), address),
                (String(localized: "Port"), String(telnetPort))
            ]
        case .serial:
            fields = [
                (String(localized: "Device"), serial.device),
                (String(localized: "Baud rate"), String(serial.baud))
            ]
        }
        let type = (label: String(localized: "Connection type"), value: kind.title)
        return [type] + fields
    }

    static var invalidSSHAddressMessage: String {
        String(localized: "Enter a hostname, IP address, or SSH config alias. Enter the user separately.")
    }

    var validationMessage: String? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return String(localized: "Enter a name for this connection.")
        }
        switch kind {
        case .local:
            return nil
        case .ssh:
            guard Self.validToken(address), !address.hasPrefix("-"),
                  !address.contains("@"), !address.contains("/") else {
                return Self.invalidSSHAddressMessage
            }
            guard user.isEmpty || (Self.validToken(user) && !user.contains("@")) else {
                return String(localized: "Enter a username without spaces or an @ sign.")
            }
            for (index, hop) in jumpChain.enumerated() {
                switch hop {
                case .profile(let id):
                    guard let server = jumpProfiles[id] else {
                        return String(localized: "Select an available SSH connection for hop \(index + 1).")
                    }
                    if let issue = server.validationMessage { return issue }
                case .legacy(let value):
                    guard Self.validToken(value), !value.hasPrefix("-") else {
                        return String(localized: "Enter a jump host alias or user@host without spaces.")
                    }
                }
            }
            if authentication.method == .certificate {
                let path = authentication.certificatePath
                guard !path.isEmpty, path.rangeOfCharacter(from: .controlCharacters) == nil else {
                    return String(localized: "Choose an OpenSSH user certificate.")
                }
            }
        case .telnet:
            guard Self.validToken(address), !address.hasPrefix("-"),
                  address.rangeOfCharacter(from: CharacterSet(charactersIn: "@/\\[]?#")) == nil,
                  !address.contains(":") || IPv6Address(address) != nil else {
                return String(localized: "Enter a hostname or IP address.")
            }
        case .serial:
            return serial.isValid ? nil : String(localized: "Select a serial device and valid line settings.")
        }
        if let port, !(1...65535).contains(port) {
            return String(localized: "Enter a port from 1 to 65535.")
        }
        return nil
    }

    private static func validToken(_ value: String) -> Bool {
        !value.isEmpty && !value.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }
    }
}

extension HostProfile {
    private enum CodingKeys: String, CodingKey {
        case id, name, kind, address, user, port, jumpChain, identityPath, sshAuthentication, sshX11Mode, serial
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case jump
    }

    private enum AuthenticationKey: String, CodingKey {
        case method
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        kind = try values.decode(HostKind.self, forKey: .kind)
        address = try values.decode(String.self, forKey: .address)
        user = try values.decode(String.self, forKey: .user)
        port = try values.decodeIfPresent(Int.self, forKey: .port)
        if let chain = try values.decodeIfPresent([SSHJumpHop].self, forKey: .jumpChain) {
            jumpChain = chain
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            let jump = try legacy.decodeIfPresent(String.self, forKey: .jump) ?? ""
            jumpChain = jump.isEmpty ? [] : jump.split(separator: ",", omittingEmptySubsequences: false)
                .map { .legacy(String($0)) }
        }
        identityPath = try values.decode(String.self, forKey: .identityPath)
        sshX11Mode = try values.decodeIfPresent(SSHX11Mode.self, forKey: .sshX11Mode)
        serial = try values.decode(SerialSettings.self, forKey: .serial)

        if values.contains(.sshAuthentication), try !values.decodeNil(forKey: .sshAuthentication) {
            let authentication = try values.nestedContainer(keyedBy: AuthenticationKey.self, forKey: .sshAuthentication)
            if try authentication.decode(String.self, forKey: .method) != "configuration" {
                sshAuthentication = try values.decode(SSHAuthentication.self, forKey: .sshAuthentication)
                return
            }
        }
        // Older SSH profiles either omitted authentication or used the former automatic mode.
        if kind == .ssh {
            sshAuthentication = SSHAuthentication(method: identityPath.isEmpty ? .askEveryTime : .privateKey)
        }
    }
}

@MainActor @Observable
final class HostStore {
    private(set) var profiles: [HostProfile] = []
    private(set) var loadIssue: String?
    private(set) var isClearingPasswords = false
    private let defaults: UserDefaults
    private let key = "connectionProfiles.v1"
    private let passwordCleanupKey = "pendingSSHPasswordCleanup.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: key) else { return }
        do {
            profiles = try JSONDecoder().decode([HostProfile].self, from: data)
        } catch {
            loadIssue = String(localized: "Saved connections could not be read. The original data is still stored.")
        }
    }

    func save(_ profile: HostProfile, password: String?) throws -> HostProfile {
        try checkPasswordMutation()
        var profile = profile
        let previous = profiles.first { $0.id == profile.id }
        let oldPasswordID = previous?.sshPasswordID
        if profile.kind == .ssh, profile.authentication.method == .password {
            var authentication = profile.authentication
            let sameTarget = previous.map { profile.hasSameSSHTarget(as: $0) } == true
            let canReuse = sameTarget && oldPasswordID != nil
                && !profiles.contains { $0.id != profile.id && $0.sshPasswordID == oldPasswordID }
            if password != nil {
                authentication.passwordID = canReuse ? oldPasswordID : UUID()
                authentication.passwordRevision = UUID()
            } else if sameTarget, authentication.passwordID == oldPasswordID {
                authentication.passwordRevision = previous?.authentication.passwordRevision
            } else {
                authentication.passwordID = nil
                authentication.passwordRevision = nil
            }
            profile.sshAuthentication = authentication
        } else {
            profile.sshAuthentication?.passwordID = nil
            profile.sshAuthentication?.passwordRevision = nil
        }
        var updated = profiles
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            updated.append(profile)
        }
        let data = try encoded(updated)
        let passwordID = profile.sshPasswordID
        if oldPasswordID != passwordID {
            // Record both candidates before touching either store. Only unreferenced IDs may be deleted.
            try queuePasswordCleanup([oldPasswordID, passwordID].compactMap { $0 })
        }
        if let password, let passwordID {
            try SSHPasswordKeychain.save(password, id: passwordID, updating: passwordID == oldPasswordID)
        }
        update(updated, data: data)
        retryPasswordCleanup()
        return profile
    }

    func remove(_ profile: HostProfile) throws {
        try checkPasswordMutation()
        let updated = profiles.filter { $0.id != profile.id }
        let data = try encoded(updated)
        if let id = profiles.first(where: { $0.id == profile.id })?.sshPasswordID {
            try queuePasswordCleanup([id])
        }
        update(updated, data: data)
        retryPasswordCleanup()
    }

    func clearPasswords() async throws {
        try checkPasswordMutation()
        isClearingPasswords = true
        defer { isClearingPasswords = false }
        let updated = profiles.map { profile in
            var profile = profile
            profile.sshAuthentication?.passwordID = nil
            profile.sshAuthentication?.passwordRevision = nil
            return profile
        }
        let data = loadIssue == nil ? try encoded(updated) : nil
        try await Task.detached { try SSHPasswordKeychain.removeAll() }.value
        if let data { update(updated, data: data) }
        defaults.removeObject(forKey: passwordCleanupKey)
    }

    private func checkPasswordMutation() throws {
        if isClearingPasswords {
            throw MacTernError(message: String(localized: "Wait for MacTern to finish clearing its Keychain items."))
        }
    }

    private var pendingPasswordCleanup: Set<UUID> {
        Set((defaults.stringArray(forKey: passwordCleanupKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    private func queuePasswordCleanup(_ ids: [UUID]) throws {
        defaults.set(pendingPasswordCleanup.union(ids).map(\.uuidString), forKey: passwordCleanupKey)
        guard defaults.synchronize() else {
            throw MacTernError(message: String(localized: "Could not record the change to the saved SSH password."))
        }
    }

    private func retryPasswordCleanup() {
        let pending = pendingPasswordCleanup
        // Make the profile change durable before removing credentials from the previous snapshot.
        guard !pending.isEmpty, defaults.synchronize() else { return }
        let referenced = Set(profiles.compactMap(\.sshPasswordID))
        var remaining: [String] = []
        for id in pending.subtracting(referenced) {
            do { try SSHPasswordKeychain.remove(id: id) }
            catch { remaining.append(id.uuidString) }
        }
        defaults.set(remaining, forKey: passwordCleanupKey)
    }

    private func encoded(_ updated: [HostProfile]) throws -> Data {
        if let loadIssue { throw MacTernError(message: loadIssue) }
        return try JSONEncoder().encode(updated)
    }

    private func update(_ updated: [HostProfile], data: Data) {
        defaults.set(data, forKey: key)
        profiles = updated
    }
}

struct MacTernError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
