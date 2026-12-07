import Foundation
import Observation

@MainActor @Observable
final class LANDeviceAssignments {
    static let shared = LANDeviceAssignments()

    private static let namesKey = "lanScanDeviceNames"
    private static let vendorsKey = "lanScanDeviceVendors"
    private let defaults: UserDefaults
    private var names: [String: String]
    private var vendors: [String: String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        names = Self.load(Self.namesKey, from: defaults)
        vendors = Self.load(Self.vendorsKey, from: defaults)
    }

    func name(for key: String) -> String? { names[key] }
    func vendor(for mac: String) -> String? { vendors[mac] }

    func setName(_ name: String, for key: String, replacing fallbackKey: String? = nil) {
        names[key] = LANDeviceDiscovery.text(name)
        if let fallbackKey { names[fallbackKey] = nil }
        persist(names, as: Self.namesKey)
    }

    func setVendor(_ vendor: String, for mac: String) {
        vendors[mac] = LANDeviceDiscovery.text(vendor)
        persist(vendors, as: Self.vendorsKey)
    }

    private static func load(_ key: String, from defaults: UserDefaults) -> [String: String] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func persist(_ entries: [String: String], as key: String) {
        if let encoded = try? JSONEncoder().encode(entries) { defaults.set(encoded, forKey: key) }
    }
}
