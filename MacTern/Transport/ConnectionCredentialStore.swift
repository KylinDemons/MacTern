import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

enum CredentialStorageMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case keychain, encryptedVault, plaintext

    var id: Self { self }

    var title: String {
        switch self {
        case .keychain: String(localized: "macOS Keychain")
        case .encryptedVault: String(localized: "MacTern Encrypted Vault")
        case .plaintext: String(localized: "Unencrypted (Not Recommended)")
        }
    }

    var savedPasswordStatus: LocalizedStringResource {
        switch self {
        case .keychain: "Saved in Keychain"
        case .encryptedVault: "Saved in Encrypted Vault"
        case .plaintext: "Saved Unencrypted"
        }
    }

    var passwordSaveNotice: LocalizedStringResource {
        switch self {
        case .keychain: "Password changes will be saved to macOS Keychain."
        case .encryptedVault: "Password changes will be saved to the MacTern encrypted vault."
        case .plaintext: "Password changes will be saved without encryption."
        }
    }
}

enum CredentialVaultError: LocalizedError {
    case locked, invalidPassword, invalidVault, missingCredential, destinationExists, cleanupPending, busy
    case touchIDUnavailable, touchIDFailed

    var errorDescription: String? {
        switch self {
        case .locked: String(localized: "Unlock the credential vault in Settings → Security.")
        case .invalidPassword: String(localized: "The master password is incorrect or the vault was modified.")
        case .invalidVault: String(localized: "The credential vault could not be read or uses an unsupported format.")
        case .missingCredential: String(localized: "A saved connection credential is missing. Re-enter it or remove its saved reference before migrating.")
        case .destinationExists: String(localized: "The Keychain already contains a matching credential. Migration did not replace it.")
        case .cleanupPending: String(localized: "Some temporary or migrated Keychain items could not be removed. Retry cleanup in Settings → Security.")
        case .busy: String(localized: "Another MacTern operation is using the credential store. Try again.")
        case .touchIDUnavailable: String(localized: "Touch ID is unavailable on this Mac. You can use the vault master password.")
        case .touchIDFailed: String(localized: "Touch ID couldn’t unlock this vault. Use the master password. If your fingerprints changed, turn Touch ID off and set it up again.")
        }
    }
}

private struct CredentialVaultEnvelope: Codable {
    // Version 1 uses PBKDF2-HMAC-SHA256 and AES-256-GCM.
    static let iterations: UInt32 = 600_000
    static let associatedData = Data("MacTern Credential Vault v1".utf8)
    let salt: Data
    let sealed: Data

    static func randomSalt() throws -> Data {
        var salt = Data(count: 32)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw CredentialVaultError.invalidVault }
        return salt
    }

    static func deriveKey(password: String, salt: Data) throws -> SymmetricKey {
        guard salt.count == 32 else { throw CredentialVaultError.invalidVault }
        let password = Data(password.utf8)
        var key = Data(count: 32)
        defer { key.resetBytes(in: 0..<key.count) }
        let status = password.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                key.withUnsafeMutableBytes { keyBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes.bindMemory(to: Int8.self).baseAddress, passwordBytes.count,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, saltBytes.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                                         keyBytes.bindMemory(to: UInt8.self).baseAddress, keyBytes.count)
                }
            }
        }
        guard status == kCCSuccess else { throw CredentialVaultError.invalidVault }
        return SymmetricKey(data: key)
    }

    init(_ credentials: [UUID: Data], salt: Data, key: SymmetricKey) throws {
        self.salt = salt
        let payload = try JSONEncoder().encode(credentials)
        guard let bytes = try AES.GCM.seal(payload, using: key, authenticating: Self.associatedData).combined else {
            throw CredentialVaultError.invalidVault
        }
        sealed = bytes
    }

    func open(using key: SymmetricKey) throws -> [UUID: Data] {
        let payload: Data
        do {
            payload = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: Self.associatedData)
        } catch {
            throw CredentialVaultError.invalidPassword
        }
        return try JSONDecoder().decode([UUID: Data].self, from: payload)
    }
}

final class ConnectionCredentialStore: @unchecked Sendable {
    struct PasswordWrite {
        let id: UUID
        let password: String
        var updating = false
    }

    private struct State: Codable {
        var version = 1
        var mode = CredentialStorageMode.keychain
        var vault: CredentialVaultEnvelope?
        var plaintextPasswords: [String: String]?
        // Journals staged writes to Keychain and source copies that still need removal.
        var keychainCleanup: [UUID] = []
        var verifyVaultBeforeCleanup: Bool? = nil
        var removeRetiredKeychainService: Bool? = nil
        var touchID: CredentialVaultTouchID? = nil

        var hasPendingKeychainCleanup: Bool {
            removeRetiredKeychainService == true || !keychainCleanup.isEmpty
        }
    }

    private let directory: URL
    private let memoryLock = NSLock()
    private var unlockedKey: (salt: Data, key: SymmetricKey)?

    init(directory: URL = MacTernData.directory.appendingPathComponent("Credentials", isDirectory: true)) {
        self.directory = directory
    }

    private var stateURL: URL { directory.appendingPathComponent("Store.json") }

    func status() throws -> (mode: CredentialStorageMode, unlocked: Bool, cleanupPending: Bool, touchIDEnabled: Bool) {
        let state = try load()
        return (state.mode, state.vault.map { key(for: $0) != nil } ?? false, state.hasPendingKeychainCleanup, state.touchID != nil)
    }

    func lock() {
        memoryLock.withLock { unlockedKey = nil }
    }

    func unlock(password: String) throws {
        try withStoreLock {
            guard let vault = try load().vault else { throw CredentialVaultError.invalidVault }
            let key = try CredentialVaultEnvelope.deriveKey(password: password, salt: vault.salt)
            _ = try vault.open(using: key)
            memoryLock.withLock { unlockedKey = (vault.salt, key) }
        }
    }

    func enableTouchID(password: String, context: LAContext) throws {
        try withStoreLock {
            var state = try load()
            guard let vault = state.vault else { throw CredentialVaultError.invalidVault }
            let key = try CredentialVaultEnvelope.deriveKey(password: password, salt: vault.salt)
            _ = try vault.open(using: key)
            let touchID = try CredentialVaultTouchID(vaultKey: key, salt: vault.salt, context: context)
            // Test the protected private-key operation before committing enrollment.
            _ = try vault.open(using: touchID.unlock(salt: vault.salt, context: context))
            state.touchID = touchID
            try persist(state)
            memoryLock.withLock { unlockedKey = (vault.salt, key) }
        }
    }

    func unlockWithTouchID(context: LAContext) throws {
        try withStoreLock {
            let state = try load()
            guard let vault = state.vault, let touchID = state.touchID else { throw CredentialVaultError.touchIDUnavailable }
            let key = try touchID.unlock(salt: vault.salt, context: context)
            _ = try vault.open(using: key)
            memoryLock.withLock { unlockedKey = (vault.salt, key) }
        }
    }

    func disableTouchID() throws {
        try withStoreLock {
            var state = try load()
            guard state.touchID != nil else { return }
            state.touchID = nil
            try persist(state)
        }
    }

    func requireTouchIDVaultUnlocked() throws {
        let state = try load()
        if state.touchID != nil, let vault = state.vault, key(for: vault) == nil {
            throw CredentialVaultError.locked
        }
    }

    func read(id: UUID, allowInteraction: Bool) throws -> Data? {
        let state = try load()
        return switch state.mode {
        case .keychain: try SSHPasswordKeychain.read(id: id, allowInteraction: allowInteraction)
        case .encryptedVault: try open(state).values[id]
        case .plaintext: state.plaintextPasswords?[id.uuidString].map { Data($0.utf8) }
        }
    }

    func save(_ writes: [PasswordWrite]) throws {
        guard !writes.isEmpty else { return }
        guard writes.allSatisfy({ SSHPasswordKeychain.isValid($0.password) }) else {
            throw MacTernError(message: String(localized: "Enter an SSH password under 1,023 UTF-8 bytes with no line breaks or null characters."))
        }
        try withStoreLock {
            var state = try load()
            switch state.mode {
            case .keychain:
                for write in writes {
                    try SSHPasswordKeychain.save(write.password, id: write.id, updating: write.updating)
                }
            case .encryptedVault:
                let opened = try open(state)
                var values = opened.values
                for write in writes { values[write.id] = Data(write.password.utf8) }
                state.vault = try CredentialVaultEnvelope(values, salt: opened.salt, key: opened.key)
                try persist(state)
            case .plaintext:
                for write in writes { state.plaintextPasswords?[write.id.uuidString] = write.password }
                try persist(state)
            }
        }
    }

    func remove(ids: Set<UUID>) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        return try withStoreLock {
            var state = try load()
            switch state.mode {
            case .keychain:
                var remaining: Set<UUID> = []
                for id in ids {
                    do { try SSHPasswordKeychain.remove(id: id) }
                    catch { remaining.insert(id) }
                }
                return remaining
            case .encryptedVault:
                let opened = try open(state)
                var values = opened.values
                for id in ids { values.removeValue(forKey: id) }
                guard values.count != opened.values.count else { return [] }
                state.vault = try CredentialVaultEnvelope(values, salt: opened.salt, key: opened.key)
                try persist(state)
            case .plaintext:
                let removed = ids.filter { state.plaintextPasswords?.removeValue(forKey: $0.uuidString) != nil }
                guard !removed.isEmpty else { return [] }
                if state.removeRetiredKeychainService == true { state.keychainCleanup.removeAll(where: removed.contains) }
                try persist(state)
            }
            return []
        }
    }

    func clearKeychain() throws -> Bool {
        try withStoreLock {
            guard try load().mode == .keychain else { return false }
            try SSHPasswordKeychain.removeAll()
            return true
        }
    }

    func resetVault() throws -> Bool {
        try withStoreLock {
            var state = try load()
            guard state.mode == .encryptedVault else { return false }
            // The user explicitly confirmed discarding the vault and its interrupted migration copies.
            try cleanKeychain(&state, verifyDestination: false)
            guard !state.hasPendingKeychainCleanup else { throw CredentialVaultError.cleanupPending }
            try persist(State())
            lock()
            return true
        }
    }

    func retryMigrationCleanup() throws {
        try withStoreLock {
            var state = try load()
            try cleanKeychain(&state)
            guard !state.hasPendingKeychainCleanup else { throw CredentialVaultError.cleanupPending }
        }
    }

    func migrate(to destination: CredentialStorageMode, ids: Set<UUID>, masterPassword: String?,
                 includeUnreferencedKeychainItems: Bool = true) throws {
        try withStoreLock {
            var state = try load()
            guard state.mode != destination else { return }
            try cleanKeychain(&state)
            guard !state.hasPendingKeychainCleanup else { throw CredentialVaultError.cleanupPending }
            let passwords = try migrationPasswords(for: ids, in: state)
            let retiresKeychain = state.mode == .keychain
            let removeKeychainService = retiresKeychain && includeUnreferencedKeychainItems
            let cleanupIDs = retiresKeychain ? Array(ids) : []
            switch destination {
            case .encryptedVault:
                guard let masterPassword, masterPassword.count >= 12 else { throw CredentialVaultError.invalidPassword }
                let salt = try CredentialVaultEnvelope.randomSalt()
                let key = try CredentialVaultEnvelope.deriveKey(password: masterPassword, salt: salt)
                let values = passwords.mapValues { Data($0.utf8) }
                let vault = try CredentialVaultEnvelope(values, salt: salt, key: key)
                guard try vault.open(using: key) == values else { throw CredentialVaultError.invalidVault }
                state = State(mode: .encryptedVault, vault: vault,
                              keychainCleanup: removeKeychainService ? [] : cleanupIDs,
                              verifyVaultBeforeCleanup: !removeKeychainService && !cleanupIDs.isEmpty ? true : nil,
                              removeRetiredKeychainService: removeKeychainService ? true : nil)
                try persist(state)
                memoryLock.withLock { unlockedKey = (salt, key) }
                // A cleanup failure leaves the destination active and the source copies journaled.
                try? cleanCommittedKeychainSource()
            case .plaintext:
                let values = Dictionary(uniqueKeysWithValues: passwords.map { ($0.key.uuidString, $0.value) })
                state = State(mode: .plaintext, plaintextPasswords: values,
                              keychainCleanup: cleanupIDs,
                              verifyVaultBeforeCleanup: !removeKeychainService && !cleanupIDs.isEmpty ? true : nil,
                              removeRetiredKeychainService: removeKeychainService ? true : nil)
                try persist(state)
                lock()
                if (try? load().plaintextPasswords) == values { try? cleanCommittedKeychainSource() }
            case .keychain:
                for id in ids {
                    guard try SSHPasswordKeychain.read(id: id, allowInteraction: true) == nil else {
                        throw CredentialVaultError.destinationExists
                    }
                }
                state.keychainCleanup = Array(ids)
                state.verifyVaultBeforeCleanup = nil
                try persist(state)
                do {
                    for (id, password) in passwords {
                        try SSHPasswordKeychain.save(password, id: id, updating: false)
                        guard try SSHPasswordKeychain.read(id: id, allowInteraction: true) == Data(password.utf8) else {
                            throw CredentialVaultError.missingCredential
                        }
                    }
                    try persist(State())
                    lock()
                } catch {
                    try? cleanKeychain(&state)
                    throw error
                }
            }
        }
    }

    private func migrationPasswords(for ids: Set<UUID>, in state: State) throws -> [UUID: String] {
        let encrypted = state.mode == .encryptedVault ? try open(state).values : [:]
        var passwords: [UUID: String] = [:]
        for id in ids {
            let password: String?
            switch state.mode {
            case .keychain:
                password = try SSHPasswordKeychain.read(id: id, allowInteraction: true).flatMap { String(data: $0, encoding: .utf8) }
            case .encryptedVault:
                password = encrypted[id].flatMap { String(data: $0, encoding: .utf8) }
            case .plaintext:
                password = state.plaintextPasswords?[id.uuidString]
            }
            guard let password, SSHPasswordKeychain.isValid(password) else { throw CredentialVaultError.missingCredential }
            passwords[id] = password
        }
        return passwords
    }

    private func cleanCommittedKeychainSource() throws {
        var written = try load()
        try cleanKeychain(&written)
    }

    private func cleanKeychain(_ state: inout State, verifyDestination: Bool = true) throws {
        guard state.hasPendingKeychainCleanup else { return }
        if verifyDestination, state.removeRetiredKeychainService == true || state.verifyVaultBeforeCleanup == true {
            if let plaintext = state.plaintextPasswords {
                guard state.keychainCleanup.allSatisfy({ id in
                    plaintext[id.uuidString].map(SSHPasswordKeychain.isValid) == true
                }) else { throw CredentialVaultError.missingCredential }
            } else {
                _ = try open(state)
            }
        }
        if state.removeRetiredKeychainService == true {
            try SSHPasswordKeychain.removeAll()
            state.removeRetiredKeychainService = nil
            state.keychainCleanup = []
            state.verifyVaultBeforeCleanup = nil
            try persist(state)
            return
        }
        var remaining: [UUID] = []
        for id in state.keychainCleanup {
            do { try SSHPasswordKeychain.remove(id: id) }
            catch { remaining.append(id) }
        }
        state.keychainCleanup = remaining
        if remaining.isEmpty { state.verifyVaultBeforeCleanup = nil }
        try persist(state)
    }

    private func key(for vault: CredentialVaultEnvelope) -> SymmetricKey? {
        memoryLock.withLock { unlockedKey?.salt == vault.salt ? unlockedKey?.key : nil }
    }

    private func open(_ state: State) throws -> (values: [UUID: Data], salt: Data, key: SymmetricKey) {
        guard let vault = state.vault else { throw CredentialVaultError.invalidVault }
        guard let key = key(for: vault) else { throw CredentialVaultError.locked }
        return (try vault.open(using: key), vault.salt, key)
    }

    private func load() throws -> State {
        let data: Data
        do { data = try Data(contentsOf: stateURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return State() }
        guard let state = try? JSONDecoder().decode(State.self, from: data), state.version == 1,
              (state.mode == .encryptedVault) == (state.vault != nil),
              (state.mode == .plaintext) == (state.plaintextPasswords != nil),
              state.mode == .encryptedVault || state.touchID == nil,
              state.mode != .keychain || !state.hasPendingKeychainCleanup else {
            throw CredentialVaultError.invalidVault
        }
        return state
    }

    private func persist(_ state: State) throws {
        let stagingURL = directory.appendingPathComponent("Store.pending")
        let data = try JSONEncoder().encode(state)
        // The store lock serializes access to the staging path. Set permissions before writing any data.
        let descriptor = Darwin.open(stagingURL.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        guard fchmod(descriptor, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(stagingURL.path, stateURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func withStoreLock<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let descriptor = Darwin.open(directory.appendingPathComponent("Store.lock").path,
                                     O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw CredentialVaultError.busy }
        let stagingURL = directory.appendingPathComponent("Store.pending")
        do { try FileManager.default.removeItem(at: stagingURL) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        return try operation()
    }
}
