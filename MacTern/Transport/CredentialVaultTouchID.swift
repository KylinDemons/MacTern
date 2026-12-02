import CryptoKit
import Foundation
import LocalAuthentication
import Security

struct CredentialVaultTouchID: Codable {
    private static let binding = Data("MacTern Vault Touch ID Unlock v1".utf8)
    private let enclaveKey: Data
    private let peerPublicKey: Data
    private let wrappedVaultKey: Data

    static func context(reason: String) throws -> LAContext {
        let context = LAContext()
        guard SecureEnclave.isAvailable,
              context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              context.biometryType == .touchID else {
            throw CredentialVaultError.touchIDUnavailable
        }
        context.localizedReason = reason
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
        return context
    }

    init(vaultKey: SymmetricKey, salt: Data, context: LAContext) throws {
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           [.privateKeyUsage, .biometryCurrentSet], nil) else {
            throw CredentialVaultError.touchIDUnavailable
        }
        let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access, authenticationContext: context)
        let peer = P256.KeyAgreement.PrivateKey()
        let secret = try peer.sharedSecretFromKeyAgreement(with: privateKey.publicKey)
        let wrappingKey = Self.deriveWrappingKey(secret, salt: salt)
        var keyBytes = vaultKey.withUnsafeBytes { Data($0) }
        defer { keyBytes.resetBytes(in: 0..<keyBytes.count) }
        guard let wrapped = try AES.GCM.seal(keyBytes, using: wrappingKey, authenticating: Self.binding).combined else {
            throw CredentialVaultError.invalidVault
        }
        enclaveKey = privateKey.dataRepresentation
        peerPublicKey = peer.publicKey.x963Representation
        wrappedVaultKey = wrapped
    }

    func unlock(salt: Data, context: LAContext) throws -> SymmetricKey {
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: enclaveKey, authenticationContext: context)
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: peerPublicKey)
        let wrappingKey = Self.deriveWrappingKey(try key.sharedSecretFromKeyAgreement(with: peer), salt: salt)
        var keyBytes = try AES.GCM.open(AES.GCM.SealedBox(combined: wrappedVaultKey), using: wrappingKey, authenticating: Self.binding)
        defer { keyBytes.resetBytes(in: 0..<keyBytes.count) }
        guard keyBytes.count == 32 else { throw CredentialVaultError.invalidVault }
        return SymmetricKey(data: keyBytes)
    }

    private static func deriveWrappingKey(_ secret: SharedSecret, salt: Data) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: binding, outputByteCount: 32)
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let error = error as NSError
        switch error.domain {
        case LAError.errorDomain:
            return [LAError.Code.userCancel, .appCancel, .systemCancel].contains { $0.rawValue == error.code }
        case NSOSStatusErrorDomain:
            return error.code == Int(errSecUserCanceled)
        default:
            return false
        }
    }
}
