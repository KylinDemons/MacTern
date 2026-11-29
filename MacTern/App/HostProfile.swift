import Foundation
import Observation

enum HostKind: String, Codable {
    case local, ssh, serial

    var title: String {
        switch self {
        case .local: String(localized: "Local")
        case .ssh: "SSH"
        case .serial: String(localized: "Serial")
        }
    }

    var icon: String {
        switch self {
        case .local: "laptopcomputer"
        case .ssh: "server.rack"
        case .serial: "cable.connector"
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

struct HostProfile: Identifiable, Codable, Hashable {
    var id = UUID()
    var name = ""
    var kind: HostKind = .ssh
    var address = ""
    var user = ""
    var port: Int?
    var jump = ""
    var identityPath = ""
    var serial = SerialSettings()

    static let local = HostProfile(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        name: String(localized: "This Mac"),
        kind: .local
    )

    var endpoint: String {
        switch kind {
        case .local:
            return Host.current().localizedName ?? String(localized: "Local shell")
        case .ssh:
            let peer = user.isEmpty ? address : "\(user)@\(address)"
            return port.map { String(localized: "\(peer) · port \($0)") } ?? peer
        case .serial:
            return "\(URL(fileURLWithPath: serial.device).lastPathComponent) · \(serial.summary)"
        }
    }

    var validationMessage: String? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return String(localized: "Enter a name for this connection.")
        }
        switch kind {
        case .local:
            return nil
        case .ssh:
            guard Self.validSSHToken(address), !address.hasPrefix("-"),
                  !address.contains("@"), !address.contains("/") else {
                return String(localized: "Enter a hostname, IP address, or SSH config alias. Enter the user separately.")
            }
            guard user.isEmpty || (Self.validSSHToken(user) && !user.contains("@")) else {
                return String(localized: "Enter a username without spaces or an @ sign.")
            }
            guard jump.isEmpty || (Self.validSSHToken(jump) && !jump.hasPrefix("-")) else {
                return String(localized: "Enter a jump host alias or user@host without spaces.")
            }
            if let port, !(1...65535).contains(port) {
                return String(localized: "Enter a port from 1 to 65535.")
            }
            return nil
        case .serial:
            return serial.isValid ? nil : String(localized: "Select a serial device and valid line settings.")
        }
    }

    private static func validSSHToken(_ value: String) -> Bool {
        !value.isEmpty && !value.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }
    }
}

@MainActor @Observable
final class HostStore {
    private(set) var profiles: [HostProfile] = []
    private(set) var loadIssue: String?
    private let defaults: UserDefaults
    private let key = "connectionProfiles.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: key) else { return }
        do {
            profiles = try JSONDecoder().decode([HostProfile].self, from: data)
        } catch {
            loadIssue = String(localized: "Saved connections could not be read. The original data is still stored.")
        }
    }

    func save(_ profile: HostProfile) throws {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            var updated = profiles
            updated[index] = profile
            try update(updated)
        } else {
            try update(profiles + [profile])
        }
    }

    func remove(_ profile: HostProfile) throws {
        try update(profiles.filter { $0.id != profile.id })
    }

    private func update(_ updated: [HostProfile]) throws {
        if let loadIssue { throw MacTernError(message: loadIssue) }
        defaults.set(try JSONEncoder().encode(updated), forKey: key)
        profiles = updated
    }
}

struct MacTernError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
