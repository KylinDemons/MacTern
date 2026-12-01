import Foundation

struct LinuxHostDetails: Codable {
    private enum DesktopEnvironment: Codable {
        case absent
        case unidentified
        case named([String])
    }

    private struct Disk: Codable, Hashable {
        enum Kind: String, Codable {
            case ssd, hdd, virtual, unknown

            var title: String {
                switch self {
                case .ssd: "SSD"
                case .hdd: "HDD"
                case .virtual: String(localized: "Virtual Disk")
                case .unknown: String(localized: "Unknown Type")
                }
            }
        }

        let model: String
        let kind: Kind
        let capacity: UInt64

        init?(_ record: [String]) {
            guard record.count == 5, let sectors = UInt64(record[2]), sectors > 0 else { return nil }
            let (bytes, overflow) = sectors.multipliedReportingOverflow(by: 512)
            guard !overflow else { return nil }
            model = LinuxHostDetails.hardwareName(record[1]) ?? record[0]
            let virtualModels = [
                "virtual disk", "qemu harddisk", "qemu nvme", "vbox harddisk", "virtio block",
                "xen virtual", "parallels virtual", "google persistentdisk", "amazon elastic block store"
            ]
            if record[4] == "1" || virtualModels.contains(where: model.lowercased().contains) {
                kind = .virtual
            } else {
                switch record[3] {
                case "0": kind = .ssd
                case "1": kind = .hdd
                default: kind = .unknown
                }
            }
            capacity = bytes
        }

        var description: String {
            "\(model) · \(kind.title) · \(MetricDisplay.bytes(capacity))"
        }
    }

    let release: String?
    let swapTotal: UInt64?
    let virtualizationDetails: LinuxVirtualizationDetails?
    private let desktopEnvironment: DesktopEnvironment?
    private let dockerEngine: String?
    private let memory: UInt64?
    private let memorySpecifications: [String]
    private let board: [String]
    private let firmware: [String]
    private let efi: String?
    private let efiBits: Int?
    private let secureBoot: String?
    private let tpmStatus: String?
    private let tpmVersions: [String]
    private let virtualization: String?
    private let virtualizationName: String?
    private let gpus: [String]?
    private let disks: [Disk]?

    init(fields: [String: String], records: [String: [String]]) {
        release = fields["linuxRelease"]
        swapTotal = fields["swapTotal"].flatMap(UInt64.init)
        virtualizationDetails = LinuxVirtualizationDetails(fields: fields, records: records)
        dockerEngine = fields["dockerEngine"]
        board = ["board_vendor", "board_name", "board_version"].compactMap { Self.hardwareName(fields[$0]) }
        firmware = ["bios_vendor", "bios_version", "bios_date"].compactMap { Self.hardwareName(fields[$0]) }
        efi = fields["efi"]
        efiBits = fields["efiBits"].flatMap(Int.init)
        secureBoot = fields["secureBoot"]
        tpmStatus = fields["tpmStatus"]
        tpmVersions = Set(records["tpmVersion"] ?? []).sorted()
        virtualization = fields["virtKind"]
        virtualizationName = fields["virtName"]

        func entries(_ key: String, count: Int) -> [[String]] {
            (records[key] ?? []).compactMap { line in
                let parts = line.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
                return parts.count == count ? parts : nil
            }
        }

        if fields["desktopScan"] == "1" {
            let installed = entries("desktopEntry", count: 3).compactMap { entry -> (id: String, name: String)? in
                guard let name = Self.commonDesktopName(entry[1]) ?? Self.commonDesktopName(entry[0])
                        ?? Self.hardwareName(entry[2]) else { return nil }
                return (entry[0].lowercased(), name)
            }
            let active = (records["activeDesktop"] ?? []).compactMap { desktop in
                installed.first { $0.id == desktop.lowercased() }?.name
                    ?? Self.commonDesktopName(desktop) ?? Self.hardwareName(desktop)
            }
            let names = Set(active.isEmpty ? installed.map(\.name) : active).sorted()
            if names.isEmpty {
                desktopEnvironment = fields["graphicalSession"] == "1" ? .unidentified : .absent
            } else {
                desktopEnvironment = .named(names)
            }
        } else {
            desktopEnvironment = nil
        }

        let modules = entries("memoryModule", count: 3)
        var installedMemory: UInt64? = modules.isEmpty ? nil : 0
        for module in modules {
            guard let total = installedMemory, let size = UInt64(module[0]), size > 0 else {
                installedMemory = nil
                break
            }
            let (bytes, overflow) = total.addingReportingOverflow(size)
            installedMemory = overflow ? nil : bytes
        }
        memory = installedMemory ?? fields["memory"].flatMap(UInt64.init)
        let moduleSpecifications = modules.compactMap { module -> String? in
            let rate = module[2]
            guard !rate.isEmpty else { return nil }
            guard let type = Self.hardwareName(module[1]) else { return rate }
            return "\(type) \(rate)"
        }
        memorySpecifications = Set(moduleSpecifications).sorted()

        // Join PCI, driver, and sysfs reports by device address before counting models.
        var devices: [String: String] = [:]
        for entry in entries("gpuID", count: 3) {
            guard let address = Self.pciAddress(entry[0]), !entry[1].isEmpty, !entry[2].isEmpty else { continue }
            devices[address] = "PCI \(entry[1]):\(entry[2])"
        }
        for entry in entries("gpuPCI", count: 3) {
            guard let address = Self.pciAddress(entry[0]) else { continue }
            let vendor = Self.pciVendor(entry[1])
            let model = Self.pciName(entry[2])
            guard !model.isEmpty, model != "Device" else { continue }
            devices[address] = vendor.isEmpty || model.lowercased().hasPrefix(vendor.lowercased() + " ")
                ? model : "\(vendor) \(model)"
        }
        for entry in entries("gpuNVIDIA", count: 2) {
            guard let address = Self.pciAddress(entry[0]), let model = Self.hardwareName(entry[1]) else { continue }
            devices[address] = model
        }
        for entry in entries("gpuPlatform", count: 2) {
            devices[entry[0]] = Self.hardwareName(entry[1])
        }
        gpus = !devices.isEmpty || fields["gpuScan"] == "1" ? Array(devices.values) : nil
        disks = fields["diskScan"] == "1" ? entries("disk", count: 5).compactMap(Disk.init) : nil
    }

    var motherboardDescription: String? { board.isEmpty ? nil : board.joined(separator: " · ") }

    var memoryDescription: String? {
        guard let memory else { return nil }
        let capacity = Int64(clamping: memory).formatted(.byteCount(style: .memory))
        // Older snapshots can contain memory types without transfer rates.
        let specifications = memorySpecifications.filter {
            $0.range(of: #"(?:^| )[1-9][0-9]* (?:MT/s|MHz)$"#, options: .regularExpression) != nil
        }.joined(separator: " / ")
        if specifications.isEmpty { return capacity }
        return String(localized: "\(capacity) (\(specifications))")
    }

    var firmwareDescription: String? {
        var parts = firmware
        switch efi {
        case "uefi":
            let mode = if let efiBits, [32, 64].contains(efiBits) {
                String(localized: "UEFI \(efiBits)-bit")
            } else {
                "UEFI"
            }
            parts.insert(mode, at: 0)
        case "notDetected": parts.insert(String(localized: "UEFI Boot Not Detected"), at: 0)
        default: break
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var secureBootDescription: String {
        switch secureBoot {
        case "enabled": String(localized: "Enabled")
        case "disabled": String(localized: "Disabled")
        default: String(localized: "Unknown")
        }
    }

    var tpmDescription: String {
        if !tpmVersions.isEmpty {
            return tpmVersions.map { $0 == "2" ? "TPM 2.0" : "TPM 1.x" }.joined(separator: " / ")
        }
        switch tpmStatus {
        case "present": return String(localized: "Detected")
        case "notDetected": return String(localized: "Not Detected")
        default: return String(localized: "Unknown")
        }
    }

    var virtualizationDescription: String {
        let kind: String
        switch virtualization {
        case "physical": return String(localized: "Physical Machine")
        case "vm": kind = String(localized: "Virtual Machine")
        case "container": kind = String(localized: "Container")
        case "wsl": return "WSL"
        default: return String(localized: "Unknown")
        }

        guard let virtualizationName, virtualizationName != "other" else { return kind }
        let platform = switch virtualizationName {
        case "kvm": "KVM"
        case "qemu": "QEMU"
        case "vmware": "VMware"
        case "oracle": "VirtualBox"
        case "microsoft": "Hyper-V"
        case "apple": "Apple Virtualization"
        case "xen": "Xen"
        case "amazon": "Amazon EC2 Nitro"
        case "google": "Google Compute Engine"
        case "parallels": "Parallels"
        case "docker": "Docker"
        case "podman": "Podman"
        case "lxc": "LXC"
        default: virtualizationName
        }
        return String(localized: "\(kind) (\(platform))")
    }

    var gpuDescription: String? { Self.groupedDescription(gpus) { $0 } }

    var diskDescription: String? { Self.groupedDescription(disks) { $0.description } }

    var desktopEnvironmentDescription: String? {
        switch desktopEnvironment {
        case .absent: Self.absentDescription
        case .unidentified: String(localized: "Graphical Session")
        case .named(let names): names.joined(separator: " · ")
        case nil: nil
        }
    }

    var dockerEngineDescription: String? {
        switch dockerEngine {
        case "none": Self.absentDescription
        case "unknown": String(localized: "Unknown")
        default: dockerEngine
        }
    }

    private static var absentDescription: String {
        String(localized: "host.inventory.none", defaultValue: "None")
    }

    func swapDescription(used: UInt64?) -> String? {
        guard let swapTotal else { return nil }
        guard swapTotal > 0 else { return String(localized: "None") }
        let capacity = Int64(clamping: swapTotal).formatted(.byteCount(style: .memory))
        guard let used, used <= swapTotal else { return capacity }
        let usage = Int64(clamping: used).formatted(.byteCount(style: .memory))
        return String(localized: "\(usage) used of \(capacity)")
    }

    private static func groupedDescription<Device: Hashable>(_ devices: [Device]?,
                                                              label: (Device) -> String) -> String? {
        guard let devices else { return nil }
        guard !devices.isEmpty else { return String(localized: "Not Detected") }
        return Dictionary(grouping: devices, by: { $0 })
            .map { (label($0.key), $0.value.count) }
            .sorted { first, second in
                if first.1 != second.1 { return first.1 > second.1 }
                let order = first.0.localizedStandardCompare(second.0)
                return order == .orderedSame ? first.0 < second.0 : order == .orderedAscending
            }
            .map { "\($0.1.formatted()) × \($0.0)" }
            .joined(separator: "\n")
    }

    private static func hardwareName(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let placeholders = ["unknown", "other", "none", "n/a", "not specified", "not available",
                            "default string", "to be filled by o.e.m.", "system product name", "system version"]
        return placeholders.contains(value.lowercased()) ? nil : value
    }

    private static func commonDesktopName(_ value: String) -> String? {
        for name in value.lowercased().split(whereSeparator: { $0 == ":" || $0 == ";" }) {
            switch name.trimmingCharacters(in: .whitespaces) {
            case "gnome", "gnome-classic", "gnome-xorg", "gnome-wayland", "ubuntu", "pop": return "GNOME"
            case "kde", "plasma", "plasmawayland", "plasmax11", "plasma-x11", "plasma-wayland": return "KDE Plasma"
            case "xfce", "xfce4", "xubuntu": return "Xfce"
            case "cinnamon", "cinnamon-wayland", "x-cinnamon": return "Cinnamon"
            case "mate", "mate-wayland": return "MATE"
            case "lxqt", "lxqt-wayland": return "LXQt"
            case "lxde": return "LXDE"
            case "budgie", "budgie-desktop": return "Budgie"
            case "cosmic": return "COSMIC"
            case "pantheon": return "Pantheon"
            case "unity", "unity7": return "Unity"
            case "deepin", "dde": return "Deepin"
            default: continue
            }
        }
        return nil
    }

    private static func pciAddress(_ value: String) -> String? {
        let parts = value.split(separator: ":")
        guard parts.count == 3, let domain = UInt32(parts[0], radix: 16) else { return nil }
        return "\(domain):\(parts[1]):\(parts[2])".lowercased()
    }

    private static func pciVendor(_ value: String) -> String {
        let vendor = pciName(value)
        if vendor.hasPrefix("Intel Corporation") { return "Intel" }
        if vendor.hasPrefix("NVIDIA Corporation") { return "NVIDIA" }
        if vendor.hasPrefix("Advanced Micro Devices") { return "AMD" }
        return vendor == "Vendor" ? "" : vendor
    }

    private static func pciName(_ value: String) -> String {
        let name = value.replacingOccurrences(of: #"\s*\[[\da-fA-F]{4}\]$"#, with: "", options: .regularExpression)
        guard name.last == "]", let alias = name.lastIndex(of: "[") else { return name }
        return String(name[name.index(after: alias)..<name.index(before: name.endIndex)])
    }
}
