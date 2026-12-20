import Foundation

enum SystemTool: String, CaseIterable, Identifiable {
    case containers, processes, services, firewall, journal

    var id: Self { self }

    func title(for platform: SSHPlatform) -> String {
        switch self {
        case .processes: String(localized: "Processes")
        case .services: String(localized: "Services")
        case .containers: String(localized: "Containers")
        case .firewall: String(localized: "Firewall")
        case .journal:
            switch platform {
            case .macOS: String(localized: "Unified Log")
            case .windows: String(localized: "Event Logs")
            case .linux, .unknown: String(localized: "Journal")
            }
        }
    }

    var icon: String {
        switch self {
        case .processes: "list.bullet.rectangle"
        case .services: "gearshape.2"
        case .containers: "shippingbox"
        case .firewall: "shield.lefthalf.filled"
        case .journal: "doc.text"
        }
    }

    var unavailableMessage: String? {
        switch self {
        case .processes, .services, .firewall, .journal: nil
        case .containers: String(localized: "Docker and Podman are unavailable on this host.")
        }
    }
}
