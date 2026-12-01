import Foundation
import LocalAuthentication
import Observation

@MainActor @Observable
final class ConnectionSecurity {
    private let defaults: UserDefaults
    private let key = "verifyRemoteConnections.v1"
    private(set) var isRequired: Bool
    private(set) var isAuthenticating = false
    @ObservationIgnored private var context: LAContext?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isRequired = defaults.bool(forKey: key)
    }

    func setRequired(_ required: Bool) async throws {
        guard isRequired != required, !isAuthenticating else { return }
        if !required {
            try await verify(reason: String(localized: "turn off identity verification for new connections",
                                            comment: "Fragment without final punctuation for the macOS authentication dialog title."))
        }
        defaults.set(required, forKey: key)
        isRequired = required
    }

    func verify(reason: String) async throws {
        guard !isAuthenticating else { throw CancellationError() }
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        self.context = context
        isAuthenticating = true
        defer {
            context.invalidate()
            self.context = nil
            isAuthenticating = false
        }
        do {
            let verified = try await withTaskCancellationHandler {
                try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            } onCancel: {
                context.invalidate()
            }
            guard verified else {
                throw MacTernError(message: String(localized: "macOS could not verify your identity."))
            }
            guard self.context === context else { throw CancellationError() }
            try Task.checkCancellation()
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            throw CancellationError()
        }
    }

    func cancelVerification() {
        context?.invalidate()
        context = nil
    }
}
