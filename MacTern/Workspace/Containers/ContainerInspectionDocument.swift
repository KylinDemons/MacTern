import CoreFoundation
import Foundation

struct ContainerInspectionDocument {
    struct Field: Identifiable {
        enum Name: Hashable {
            case key(String)
            case item(Int)
        }

        enum Value {
            case string(String)
            case number(String)
            case boolean(Bool)
            case null
            case collection([Field], empty: String)
        }

        let name: Name
        let title: LocalizedStringResource?
        let value: Value
        let initiallyExpanded: Bool

        var id: Name { name }
    }

    let rawJSON: String
    let fields: [Field]

    init(rawJSON: String, kind: ContainerInspectionKind) throws {
        guard let objects = try? JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [[String: Any]],
              !objects.isEmpty else {
            throw MacTernError(message: String(localized: "The engine returned incomplete inspection data."))
        }
        self.rawJSON = rawJSON
        if objects.count == 1 {
            fields = Self.fields(in: objects[0], kind: kind, path: [])
        } else {
            fields = Self.items(in: objects, kind: kind, path: [])
        }
    }

    private static func fields(in object: [String: Any], kind: ContainerInspectionKind, path: [String]) -> [Field] {
        let order = keyOrder(for: kind, path: path)
        return object.sorted { lhs, rhs in
            let left = order.firstIndex(of: lhs.key.lowercased()) ?? order.count
            let right = order.firstIndex(of: rhs.key.lowercased()) ?? order.count
            if left != right { return left < right }
            let comparison = lhs.key.localizedStandardCompare(rhs.key)
            return comparison == .orderedSame ? lhs.key < rhs.key : comparison == .orderedAscending
        }.map { key, source in
            let normalized = key.lowercased()
            let fieldPath = path + [normalized]
            let value: Field.Value
            if path.isEmpty, normalized == "created", let source = source as? String,
               let date = ContainerCreationTime.parse(source) {
                value = .string(ContainerCreationTime.display(date))
            } else {
                value = Self.value(source, kind: kind, path: fieldPath)
            }
            let expands = kind == .network && (fieldPath == ["ipam"] || isSubnetList(fieldPath))
            return Field(name: .key(key), title: title(for: fieldPath, kind: kind),
                         value: value, initiallyExpanded: expands)
        }
    }

    private static func items(in array: [Any], kind: ContainerInspectionKind, path: [String]) -> [Field] {
        array.enumerated().map { index, item in
            Field(name: .item(index + 1), title: nil, value: value(item, kind: kind, path: path),
                  initiallyExpanded: kind == .network && isSubnetList(path) && index < 2)
        }
    }

    private static func value(_ source: Any, kind: ContainerInspectionKind, path: [String]) -> Field.Value {
        switch source {
        case let object as [String: Any]:
            .collection(fields(in: object, kind: kind, path: path), empty: "{}")
        case let array as [Any]:
            .collection(items(in: array, kind: kind, path: path), empty: "[]")
        case let string as String:
            .string(string)
        case let number as NSNumber:
            CFGetTypeID(number) == CFBooleanGetTypeID() ? .boolean(number.boolValue) : .number(number.stringValue)
        default:
            .null
        }
    }

    private static func keyOrder(for kind: ContainerInspectionKind, path: [String]) -> [String] {
        if kind == .network {
            switch path {
            case []: return ["name", "driver", "scope", "ipam", "subnets", "internal", "enableipv4",
                             "enableipv6", "ipv6_enabled", "id", "created", "containers"]
            case ["ipam"]: return ["config", "driver", "options"]
            default:
                if isSubnetList(path) { return ["subnet", "gateway", "iprange", "lease_range"] }
            }
        } else if path.isEmpty {
            return ["name", "id", "created", "image", "repotags", "state", "config", "hostconfig", "networksettings", "mounts"]
        }
        return []
    }

    private static func title(for path: [String], kind: ContainerInspectionKind) -> LocalizedStringResource? {
        switch path {
        case ["name"]: "Name"
        case ["id"]: "ID"
        case ["created"]: "Created"
        case ["scope"]: "Scope"
        case ["driver"], ["ipam", "driver"]: "Driver"
        case ["image"]: "Image"
        case ["state"]: "Status"
        case ["labels"]: "Labels"
        case ["options"], ["ipam", "options"]: "Options"
        case ["mounts"]: "Mounts"
        case ["internal"]: "Internal Network"
        case ["enableipv4"]: "IPv4 Enabled"
        case ["enableipv6"], ["ipv6_enabled"]: "IPv6 Enabled"
        case ["ipam"]: "IP Address Management"
        case ["ipam", "config"], ["subnets"]: "Subnets"
        case ["ipam", "config", "subnet"], ["subnets", "subnet"]: "Subnet"
        case ["ipam", "config", "gateway"], ["subnets", "gateway"]: "Gateway"
        case ["ipam", "config", "iprange"], ["subnets", "lease_range"]: "Address Range"
        case ["containers"]: "Containers"
        case ["config"] where kind != .network: "Configuration"
        default: nil
        }
    }

    private static func isSubnetList(_ path: [String]) -> Bool {
        path == ["ipam", "config"] || path == ["subnets"]
    }
}
