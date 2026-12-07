import Foundation

enum RemoteShellRuntime {
    static func helper(_ name: String) -> String {
        Bundle.main.bundleURL.appending(path: "Contents/Helpers/\(name)").path
    }
}

enum SSHClientMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case bundled, system

    var id: Self { self }

    var title: String {
        switch self {
        case .bundled: String(localized: "Bundled OpenSSH (Recommended)")
        case .system: String(localized: "System OpenSSH")
        }
    }

    func executable(_ name: String) -> String {
        switch self {
        case .bundled: RemoteShellRuntime.helper(name)
        case .system: "/usr/bin/\(name)"
        }
    }

    var ssh: String { executable("ssh") }
}
