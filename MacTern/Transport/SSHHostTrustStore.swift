import Foundation
import Observation

struct SSHHostTrustPolicy: Codable, Equatable, Sendable {
    var keys: [SSHHostKey] = []
}

@MainActor @Observable
final class SSHHostTrustStore {
    struct Fingerprint: Identifiable {
        let profileID: UUID
        let key: SSHHostKey

        var id: String { "\(profileID.uuidString)\u{0}\(key.destination)" }
    }

    private static let storageKey = "sshHostTrust.v2"
    private static let legacyPrefix = "sshOverviewTrustedHostKeys.v1."
    private let defaults: UserDefaults
    private var policies: [UUID: SSHHostTrustPolicy] = [:]
    @ObservationIgnored private var legacyPreferences: [String] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let legacy = defaults.dictionaryRepresentation().filter {
            $0.key.hasPrefix(Self.legacyPrefix)
                && UUID(uuidString: String($0.key.dropFirst(Self.legacyPrefix.count))) != nil
        }
        legacyPreferences = Array(legacy.keys)

        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: Self.storageKey) {
            policies = (try? decoder.decode([UUID: SSHHostTrustPolicy].self, from: data)) ?? [:]
        } else {
            for (preference, value) in legacy {
                guard let id = UUID(uuidString: String(preference.dropFirst(Self.legacyPrefix.count))),
                      let data = value as? Data, let keys = try? decoder.decode([SSHHostKey].self, from: data),
                      !keys.isEmpty else { continue }
                policies[id] = SSHHostTrustPolicy(keys: keys)
            }
        }
    }

    var fingerprints: [Fingerprint] {
        policies.flatMap { id, policy in policy.keys.map { Fingerprint(profileID: id, key: $0) } }
    }

    func policy(for profileID: UUID) -> SSHHostTrustPolicy {
        policies[profileID] ?? SSHHostTrustPolicy()
    }

    func remember(_ keys: [SSHHostKey], for profileID: UUID, ifUnchanged previous: SSHHostTrustPolicy) throws {
        guard policy(for: profileID) == previous else { return }
        var updated = previous
        for key in keys {
            updated.keys.removeAll { $0.destination == key.destination }
            updated.keys.append(key)
        }
        try persist(profileID, policy: updated)
    }

    func forget(_ fingerprint: Fingerprint) throws {
        var updated = policy(for: fingerprint.profileID)
        guard updated.keys.contains(fingerprint.key) else { return }
        updated.keys.removeAll { $0.destination == fingerprint.key.destination }
        try persist(fingerprint.profileID, policy: updated)
    }

    func forgetAll() throws {
        try persist([:])
    }

    func removeProfile(_ profileID: UUID) throws {
        guard policies[profileID] != nil else { return }
        try persist(profileID, policy: SSHHostTrustPolicy())
    }

    private func persist(_ profileID: UUID, policy: SSHHostTrustPolicy) throws {
        var updated = policies
        updated[profileID] = policy.keys.isEmpty ? nil : policy
        try persist(updated)
    }

    private func persist(_ updated: [UUID: SSHHostTrustPolicy]) throws {
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.storageKey)
        for preference in legacyPreferences { defaults.removeObject(forKey: preference) }
        legacyPreferences.removeAll()
        policies = updated
    }
}
