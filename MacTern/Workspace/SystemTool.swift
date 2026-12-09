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
        case .processes, .services, .journal: nil
        case .containers: String(localized: "Docker and Podman are unavailable on this host.")
        }
    }
}
