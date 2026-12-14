import Darwin
import Foundation
import LocalAuthentication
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

enum SSHFileProtocol: String, Codable, CaseIterable, Identifiable {
    case sftp, scp

    var id: Self { self }
    var title: String { rawValue.uppercased() }
}

enum SSHAddressFamily: String, Codable, CaseIterable, Identifiable {
    case automatic, ipv4, ipv6

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .ipv4: String(localized: "Force IPv4")
        case .ipv6: String(localized: "Force IPv6")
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
    var sshFileProtocol = SSHFileProtocol.sftp
    var sshAddressFamily = SSHAddressFamily.automatic
    var sshClientMode = SSHClientMode.bundled
    var sshAlgorithms = SSHAlgorithms()
    var forceLegacySSHAlgorithms = false
    var sshTerminalTransport = SSHTerminalTransport.ssh
    var mosh = MoshSettings()
    var sudoPasswordID: UUID?
    var serial = SerialSettings()
    private(set) var jumpProfiles: [UUID: HostProfile] = [:]

    static let local = HostProfile(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        name: String(localized: "This Mac"),
        kind: .local
    )

    var telnetPort: Int { port ?? Self.defaultTelnetPort }
    var canChooseSSHAddressFamily: Bool {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        var ipv4 = in_addr()
        return kind == .ssh && !host.hasPrefix("-") && host.rangeOfCharacter(from: .alphanumerics) != nil
            && host.unicodeScalars.allSatisfy(allowed.contains) && inet_aton(host, &ipv4) == 0
    }

    var effectiveSSHAddressFamily: SSHAddressFamily {
        canChooseSSHAddressFamily ? sshAddressFamily : .automatic
    }

    var requestedSSHAlgorithms: SSHAlgorithms {
        forceLegacySSHAlgorithms ? .legacyDevicePreset : sshAlgorithms
    }

    var authentication: SSHAuthentication { sshAuthentication ?? SSHAuthentication() }
    var sshPasswordID: UUID? {
        guard kind == .ssh, authentication.method == .password else { return nil }
        return authentication.passwordID
    }
    var savedPasswordIDs: [UUID] { [sshPasswordID, sudoPasswordID].compactMap { $0 } }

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
            if sshTerminalTransport == .mosh, let issue = mosh.validationMessage { return issue }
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
        case id, name, kind, address, user, port, jumpChain, identityPath, sshAuthentication, sshX11Mode
        case sshFileProtocol, sshAddressFamily, sshClientMode, sshAlgorithms, forceLegacySSHAlgorithms
        case sshTerminalTransport, mosh, sudoPasswordID, serial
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
        sshFileProtocol = try values.decodeIfPresent(SSHFileProtocol.self, forKey: .sshFileProtocol) ?? .sftp
        sshAddressFamily = try values.decodeIfPresent(SSHAddressFamily.self, forKey: .sshAddressFamily) ?? .automatic
        sshClientMode = try values.decodeIfPresent(SSHClientMode.self, forKey: .sshClientMode) ?? .bundled
        sshAlgorithms = try values.decodeIfPresent(SSHAlgorithms.self, forKey: .sshAlgorithms) ?? SSHAlgorithms()
        forceLegacySSHAlgorithms = try values.decodeIfPresent(Bool.self, forKey: .forceLegacySSHAlgorithms) ?? false
        sshTerminalTransport = try values.decodeIfPresent(SSHTerminalTransport.self, forKey: .sshTerminalTransport) ?? .ssh
        mosh = try values.decodeIfPresent(MoshSettings.self, forKey: .mosh) ?? MoshSettings()
        sudoPasswordID = try values.decodeIfPresent(UUID.self, forKey: .sudoPasswordID)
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
    private(set) var isChangingCredentialStorage = false
    private(set) var storageMode = CredentialStorageMode.keychain
    private(set) var vaultUnlocked = false
    private(set) var vaultTouchIDEnabled = false
    private(set) var migrationCleanupPending = false
    @ObservationIgnored let credentials: ConnectionCredentialStore
    private let defaults: UserDefaults
    private let key = "connectionProfiles.v1"
    private let passwordCleanupKey = "pendingSSHPasswordCleanup.v1"

    init(defaults: UserDefaults = .standard, credentials: ConnectionCredentialStore = ConnectionCredentialStore()) {
        self.defaults = defaults
        self.credentials = credentials
        refreshCredentialStorage()
        guard let data = defaults.data(forKey: key) else { return }
        do {
            profiles = try JSONDecoder().decode([HostProfile].self, from: data)
        } catch {
            loadIssue = String(localized: "Saved connections could not be read. The local data appears to be corrupted.")
        }
    }

    func clearUnreadableProfiles() {
        guard loadIssue != nil else { return }
        defaults.removeObject(forKey: key)
        loadIssue = nil
    }

    func save(_ profile: HostProfile, password: String?, sudoPassword: String? = nil) throws -> HostProfile {
        try checkPasswordMutation()
        var profile = profile
        let previous = profiles.first { $0.id == profile.id }
        let oldPasswordID = previous?.sshPasswordID
        let sameTarget = previous.map { profile.hasSameSSHTarget(as: $0) } == true
        if profile.kind == .ssh, sudoPassword != nil {
            profile.sudoPasswordID = UUID()
        } else if !sameTarget || profile.sudoPasswordID != previous?.sudoPasswordID {
            profile.sudoPasswordID = nil
        }
        if profile.kind == .ssh, profile.authentication.method == .password {
            var authentication = profile.authentication
            // When writing both passwords, stage new items so a failed Keychain write leaves both old items available.
            let canReuse = sameTarget && sudoPassword == nil && oldPasswordID.map { id in
                previous?.sudoPasswordID != id && !profiles.contains { $0.id != profile.id && $0.savedPasswordIDs.contains(id) }
            } == true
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
        let changedIDs = Set(previous?.savedPasswordIDs ?? []).symmetricDifference(profile.savedPasswordIDs)
        if !changedIDs.isEmpty {
            try queuePasswordCleanup(Array(changedIDs))
        }
        var writes: [ConnectionCredentialStore.PasswordWrite] = []
        if let password, let passwordID {
            writes.append(.init(id: passwordID, password: password, updating: passwordID == oldPasswordID))
        }
        if let sudoPassword, let id = profile.sudoPasswordID {
            writes.append(.init(id: id, password: sudoPassword))
        }
        do {
            try credentials.save(writes)
        } catch {
            retryPasswordCleanup()
            throw error
        }
        update(updated, data: data)
        retryPasswordCleanup()
        return profile
    }

    func remove(_ profile: HostProfile) throws {
        try checkPasswordMutation()
        let updated = profiles.filter { $0.id != profile.id }
        let data = try encoded(updated)
        if let ids = profiles.first(where: { $0.id == profile.id })?.savedPasswordIDs, !ids.isEmpty {
            try queuePasswordCleanup(ids)
        }
        update(updated, data: data)
        retryPasswordCleanup()
    }

    var isCredentialStorageBusy: Bool { isClearingPasswords || isChangingCredentialStorage }

    func changeCredentialStorage(to destination: CredentialStorageMode, masterPassword: String?,
                                 includeUnreferencedKeychainItems: Bool = true) async throws {
        try checkPasswordMutation()
        if let loadIssue { throw MacTernError(message: loadIssue) }
        guard defaults.synchronize() else {
            throw MacTernError(message: String(localized: "Could not record the change to the saved SSH password."))
        }
        isChangingCredentialStorage = true
        defer {
            isChangingCredentialStorage = false
            refreshCredentialStorage()
        }
        let ids = Set(profiles.flatMap(\.savedPasswordIDs))
        let credentials = self.credentials
        let source = storageMode
        try await Task.detached {
            if source == .encryptedVault, let masterPassword { try credentials.unlock(password: masterPassword) }
            try credentials.migrate(to: destination, ids: ids, masterPassword: masterPassword,
                                    includeUnreferencedKeychainItems: includeUnreferencedKeychainItems)
        }.value
        defaults.removeObject(forKey: passwordCleanupKey)
    }

    func unlockCredentialVault(password: String) async throws {
        try checkPasswordMutation()
        isChangingCredentialStorage = true
        defer {
            isChangingCredentialStorage = false
            refreshCredentialStorage()
        }
        let credentials = self.credentials
        try await Task.detached { try credentials.unlock(password: password) }.value
        retryPasswordCleanup()
    }

    func enableVaultTouchID(password: String) async throws {
        try await authenticateWithTouchID(reason: String(localized: "enable Touch ID for the credential vault")) { credentials, context in
            try credentials.enableTouchID(password: password, context: context)
        }
    }

    func unlockCredentialVaultWithTouchID() async throws {
        try await authenticateWithTouchID(reason: String(localized: "unlock the credential vault")) { credentials, context in
            do { try credentials.unlockWithTouchID(context: context) }
            catch let error as CredentialVaultError where error == .busy || error == .touchIDUnavailable { throw error }
            catch {
                if CredentialVaultTouchID.isCancellation(error) { throw CancellationError() }
                throw CredentialVaultError.touchIDFailed
            }
        }
        retryPasswordCleanup()
    }

    func disableVaultTouchID() throws {
        try checkPasswordMutation()
        try credentials.disableTouchID()
        refreshCredentialStorage()
    }

    private func authenticateWithTouchID(
        reason: String, operation: @escaping @Sendable (ConnectionCredentialStore, LAContext) throws -> Void
    ) async throws {
        try checkPasswordMutation()
        try Task.checkCancellation()
        let context = try CredentialVaultTouchID.context(reason: reason)
        isChangingCredentialStorage = true
        defer {
            context.invalidate()
            isChangingCredentialStorage = false
            refreshCredentialStorage()
        }
        let credentials = self.credentials
        do {
            try await withTaskCancellationHandler {
                try await Task.detached { try operation(credentials, context) }.value
                try Task.checkCancellation()
            } onCancel: {
                context.invalidate()
            }
        } catch {
            if Task.isCancelled || CredentialVaultTouchID.isCancellation(error) { throw CancellationError() }
            throw error
        }
    }

    func lockCredentialVault() {
        guard !isCredentialStorageBusy else { return }
        credentials.lock()
        refreshCredentialStorage()
    }

    func retryCredentialMigrationCleanup() async throws {
        try checkPasswordMutation()
        isChangingCredentialStorage = true
        defer {
            isChangingCredentialStorage = false
            refreshCredentialStorage()
        }
        let credentials = self.credentials
        try await Task.detached { try credentials.retryMigrationCleanup() }.value
    }

    func clearPasswords(in mode: CredentialStorageMode = .keychain) async throws {
        try checkPasswordMutation()
        isClearingPasswords = true
        defer {
            isClearingPasswords = false
            refreshCredentialStorage()
        }
        let credentials = self.credentials
        let updated = profiles.map { profile in
            var profile = profile
            profile.sshAuthentication?.passwordID = nil
            profile.sshAuthentication?.passwordRevision = nil
            profile.sudoPasswordID = nil
            return profile
        }
        let data = loadIssue == nil ? try encoded(updated) : nil
        let clearedActiveStorage = try await Task.detached {
            switch mode {
            case .keychain: try credentials.clearKeychain()
            case .encryptedVault: try credentials.resetVault()
            case .plaintext: false
            }
        }.value
        guard clearedActiveStorage else { return }
        if let data { update(updated, data: data) }
        defaults.removeObject(forKey: passwordCleanupKey)
    }

    private func refreshCredentialStorage() {
        guard let status = try? credentials.status() else { return }
        storageMode = status.mode
        vaultUnlocked = status.unlocked
        vaultTouchIDEnabled = status.touchIDEnabled
        migrationCleanupPending = status.cleanupPending
    }

    private func checkPasswordMutation() throws {
        if isCredentialStorageBusy { throw CredentialVaultError.busy }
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
        let referenced = Set(profiles.flatMap(\.savedPasswordIDs))
        let retired = pending.subtracting(referenced)
        let remaining = (try? credentials.remove(ids: retired)) ?? retired
        defaults.set(remaining.map(\.uuidString), forKey: passwordCleanupKey)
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
