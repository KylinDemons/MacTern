import Foundation
import IOKit

struct LocalDiskSMART: Identifiable, Sendable {
    enum Kind: Sendable {
        case ssd, hdd, unknown
    }

    enum Status: Sendable {
        case normal, advisory, critical
    }

    enum Health: Sendable {
        case nvme(NVMeHealth)
        case ata(ATAHealth)
    }

    struct NVMeHealth: Sendable {
        let criticalWarning: UInt8
        let lifeUsed: Int
        let temperatureCelsius: Int?
        let availableSpare: Int?
        let mediaErrors: UInt64?
        let bytesWritten: UInt64?
        let powerOnHours: UInt64?

        var status: Status {
            if criticalWarning != 0 { return .critical }
            // An unrepresentable 128-bit media error count is also nonzero.
            if lifeUsed >= 100 || mediaErrors != 0 { return .advisory }
            return .normal
        }

        init(_ data: NVMeSMARTData) {
            criticalWarning = data.CRITICAL_WARNING
            lifeUsed = Int(data.PERCENTAGE_USED)
            let kelvin = UInt16(littleEndian: data.TEMPERATURE)
            temperatureCelsius = kelvin > 0 && kelvin != .max ? Int(kelvin) - 273 : nil
            availableSpare = data.AVAILABLE_SPARE <= 100 ? Int(data.AVAILABLE_SPARE) : nil
            mediaErrors = Self.counter(data.MEDIA_ERRORS)
            bytesWritten = Self.counter(data.DATA_UNITS_WRITTEN).flatMap { units in
                let (bytes, overflow) = units.multipliedReportingOverflow(by: 512_000)
                return overflow ? nil : bytes
            }
            powerOnHours = Self.counter(data.POWER_ON_HOURS)
        }

        private static func counter(_ words: (UInt64, UInt64)) -> UInt64? {
            words.1 == 0 ? UInt64(littleEndian: words.0) : nil
        }
    }

    struct ATAHealth: Sendable {
        private let attributes: [UInt8: UInt64]
        let thresholdExceeded: Bool?

        var temperatureCelsius: Int? {
            guard let raw = attributes[194] ?? attributes[190] else { return nil }
            let celsius = Int(raw & 0xff)
            return (1...125).contains(celsius) ? celsius : nil
        }
        var powerOnHours: UInt64? { attributes[9] }
        var powerCycles: UInt64? { attributes[12] }
        var reallocatedSectors: UInt64? { attributes[5] }
        var pendingSectors: UInt64? { attributes[197] }
        var uncorrectableSectors: UInt64? { attributes[198] }
        var interfaceCRCErrors: UInt64? { attributes[199] }

        init(data: ATASMARTData?, thresholdExceeded: Bool?) {
            self.thresholdExceeded = thresholdExceeded
            // Conventional ATA SMART table: 30 twelve-byte entries following the revision.
            attributes = data.map { value in
                withUnsafeBytes(of: value) { bytes in
                    var counters: [UInt8: UInt64] = [:]
                    for entry in stride(from: 2, to: 362, by: 12) {
                        let id = bytes[entry]
                        guard id > 0, id < 255 else { continue }
                        counters[id] = (0..<6).reduce(0) { raw, offset in
                            raw | (UInt64(bytes[entry + 5 + offset]) << (8 * offset))
                        }
                    }
                    return counters
                }
            } ?? [:]
        }

        func status(for kind: Kind) -> Status? {
            if thresholdExceeded == true { return .critical }
            if kind == .hdd, [reallocatedSectors, pendingSectors, uncorrectableSectors]
                .contains(where: { ($0 ?? 0) > 0 }) { return .advisory }
            return thresholdExceeded == false ? .normal : nil
        }
    }

    let id: UInt64
    let bsdName: String
    let model: String
    let kind: Kind
    let bus: String?
    let capacity: UInt64?
    let rotationRate: Int?
    let isInternal: Bool
    let isNVMe: Bool

    static func list() -> [Self] {
        ioServices("IOMedia").compactMap { media -> Self? in
            guard ioProperty(media, "Whole") as? Bool == true,
                  let bsdName = ioProperty(media, "BSD Name") as? String,
                  bsdName.hasPrefix("disk"), Int(bsdName.dropFirst(4)) != nil,
                  let device = storageDevice(for: media) else { return nil }
            defer { IOObjectRelease(device) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS else { return nil }
            let characteristics = ioProperty(device, "Device Characteristics") as? [String: Any]
            let connection = ioProperty(device, "Protocol Characteristics") as? [String: Any]
            let model = (characteristics?["Product Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bus = connection?["Physical Interconnect"] as? String
            guard bus != "Virtual Interface", bus != "Secure Digital",
                  IOObjectConformsTo(media, "IOCDMedia") == 0, IOObjectConformsTo(media, "IODVDMedia") == 0,
                  IOObjectConformsTo(device, "IODiskImageBlockStorageDevice") == 0 else { return nil }
            let isNVMe = IOObjectConformsTo(device, "IONVMeBlockStorageDevice") != 0
                || ioProperty(device, "NVMe SMART Capable") as? Bool == true
            let rotation = ((characteristics?["Medium Rotation Rate"] as? NSNumber)?.intValue)
                .flatMap { $0 > 1 && $0 < 100_000 ? $0 : nil }
            let kind: Kind
            switch characteristics?["Medium Type"] as? String {
            case "Solid State": kind = .ssd
            case "Rotational": kind = .hdd
            default: kind = isNVMe ? .ssd : (rotation == nil ? .unknown : .hdd)
            }
            return Self(id: id, bsdName: bsdName, model: model.flatMap { $0.isEmpty ? nil : $0 } ?? bsdName,
                        kind: kind, bus: bus, capacity: (ioProperty(media, "Size") as? NSNumber)?.uint64Value,
                        rotationRate: rotation, isInternal: connection?["Physical Interconnect Location"] as? String == "Internal",
                        isNVMe: isNVMe)
        }.sorted {
            $0.isInternal == $1.isInternal ? $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending : $0.isInternal
        }
    }

    func readHealth() -> Health? {
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        guard let device = Self.storageDevice(for: media) else { return nil }
        defer { IOObjectRelease(device) }
        if isNVMe {
            var data = NVMeSMARTData()
            guard MacTernReadNVMeSMART(device, &data) == kIOReturnSuccess else { return nil }
            return .nvme(NVMeHealth(data))
        }
        guard ioProperty(device, "SMART Capable") as? Bool == true else { return nil }
        var data = ATASMARTData()
        var status: Int32 = -1
        let readable = MacTernReadATASMART(device, &data, &status) == kIOReturnSuccess
        guard readable || status >= 0 else { return nil }
        return .ata(ATAHealth(data: readable ? data : nil, thresholdExceeded: status >= 0 ? status != 0 : nil))
    }

    private static func storageDevice(for media: io_service_t) -> io_service_t? {
        var driver: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(media, kIOServicePlane, &driver) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(driver) }
        guard IOObjectConformsTo(driver, "IOBlockStorageDriver") != 0 else { return nil }
        var device: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(driver, kIOServicePlane, &device) == KERN_SUCCESS else { return nil }
        return device
    }
}
