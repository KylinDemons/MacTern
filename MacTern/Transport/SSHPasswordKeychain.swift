import Foundation
import LocalAuthentication
import Security

enum SSHPasswordKeychain {
    // OpenSSH's askpass response buffer accepts at most 1,023 bytes.
    static let maximumLength = 1022

    static func isValid(_ password: String) -> Bool {
        !password.isEmpty && password.utf8.count <= maximumLength
            && !password.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 })
    }

    static func save(_ password: String, id: UUID) throws {
        guard isValid(password) else {
            throw MacTernError(message: String(localized: "Enter an SSH password under 1,023 UTF-8 bytes with no line breaks or null characters."))
        }
        var attributes = query(id)
        attributes[kSecAttrLabel as String] = "MacTern SSH Password"
        attributes[kSecValueData as String] = Data(password.utf8)
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    static func read(id: UUID, allowInteraction: Bool) throws -> Data? {
        var attributes = query(id)
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction
        attributes[kSecUseAuthenticationContext as String] = context
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return item as? Data
    }

    static func remove(id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mactern.MacTern.ssh-password",
            kSecAttrAccount as String: id.uuidString
        ]
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? String(status)
            throw MacTernError(message: String(localized: "Could not access the SSH password in Keychain: \(detail)"))
        }
    }
}
