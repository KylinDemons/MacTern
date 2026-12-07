import Foundation

enum SystemTool: String, CaseIterable, Identifiable {
    case containers, processes, services, journal

    var id: Self { self }

    var title: String {
        switch self {
        case .processes: String(localized: "Processes")
        case .services: String(localized: "Services")
        case .containers: String(localized: "Containers")
        case .journal: String(localized: "Journal")
        }
    }

    var icon: String {
        switch self {
        case .processes: "list.bullet.rectangle"
        case .services: "gearshape.2"
        case .containers: "shippingbox"
        case .journal: "doc.text"
        }
    }

    var unavailableMessage: String? {
        switch self {
        case .processes, .services: nil
        case .containers: String(localized: "Docker and Podman are unavailable on this host.")
        case .journal: String(localized: "journalctl is unavailable on this host.")
        }
    }

    var command: String? {
        switch self {
        case .processes, .services, .containers: nil
        case .journal:
            #"""
            if ! command -v journalctl >/dev/null 2>&1; then exit 64; fi
            LC_ALL=C journalctl -n 150 --no-pager
            """#
        }
    }
}
