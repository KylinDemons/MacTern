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
        case .processes: nil
        case .services: String(localized: "systemctl is unavailable on this host.")
        case .containers: String(localized: "Docker and Podman are unavailable on this host.")
        case .journal: String(localized: "journalctl is unavailable on this host.")
        }
    }

    var command: String {
        switch self {
        case .processes:
            #"""
            export LC_ALL=C
            (ps -eo pid,user,pcpu,pmem,comm --sort=-pcpu 2>/dev/null || ps) | head -n 61
            """#
        case .services:
            #"""
            if ! command -v systemctl >/dev/null 2>&1; then exit 64; fi
            LC_ALL=C systemctl --no-pager --plain list-units --type=service --all
            """#
        case .containers:
            #"""
            export LC_ALL=C
            if command -v docker >/dev/null 2>&1; then
                docker ps -a
            elif command -v podman >/dev/null 2>&1; then
                podman ps -a
            else
                exit 64
            fi
            """#
        case .journal:
            #"""
            if ! command -v journalctl >/dev/null 2>&1; then exit 64; fi
            LC_ALL=C journalctl -n 150 --no-pager
            """#
        }
    }
}
