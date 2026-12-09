import Foundation

struct ManagedContainerNetwork: Identifiable {
    let id: String
    let name: String
    let driver: String
    let isInternal: Bool

    init(_ fields: [String]) {
        id = fields[0]
        name = fields[1]
        driver = fields[2]
        isInternal = fields[3] == "true"
    }

    func canRemove(on engine: ContainerEngine) -> Bool {
        switch engine {
        case .docker: !["bridge", "host", "none", "ingress"].contains(name)
        case .podman: name != "podman"
        }
    }
}

enum ContainerInspectionKind: String {
    case container, image, network
}

struct ContainerNetworkConfiguration {
    private enum ValidationError: LocalizedError {
        case name, subnet, gateway

        var errorDescription: String? {
            switch self {
            case .name:
                String(localized: "Use letters, digits, periods, underscores, or hyphens for the network name. Start with a letter or digit.")
            case .subnet:
                String(localized: "Enter an IPv4 subnet in CIDR notation, such as 172.28.0.0/24.")
            case .gateway:
                String(localized: "Enter a usable IPv4 gateway address within the specified subnet.")
            }
        }
    }

    var name = ""
    var subnet = ""
    var gateway = ""
    var isInternal = false

    func arguments() throws -> [String] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let subnet = subnet.trimmingCharacters(in: .whitespacesAndNewlines)
        let gateway = gateway.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil else {
            throw ValidationError.name
        }

        var arguments = ["create", "--driver", "bridge"]
        if isInternal { arguments.append("--internal") }
        if !subnet.isEmpty {
            guard let range = try? IPv4Subnet(address: subnet, prefixOrMask: "") else {
                throw ValidationError.subnet
            }
            arguments += ["--subnet", range.cidr]
            if !gateway.isEmpty {
                guard let address = IPv4Subnet.parseAddress(gateway), range.usableAddresses.contains(address) else {
                    throw ValidationError.gateway
                }
                arguments += ["--gateway", IPv4Subnet.formatAddress(address)]
            }
        } else if !gateway.isEmpty {
            throw ValidationError.gateway
        }
        return arguments + ["--", name]
    }
}
