import Foundation
import IOKit
import Security

enum LocalRegulatoryInfo {
    static func modelNumber() -> String? {
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }

        let property = ioProperty(device, "regulatory-model-number")
        let code = if let bytes = property as? Data {
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .ascii)
        } else {
            property as? String
        }
        guard let code, code.utf8.count == 5, code.hasPrefix("A"),
              code.utf8.dropFirst().allSatisfy({ (48...57).contains($0) }) else { return nil }
        return code
    }

    static func manufactureDate() -> Date? {
        let directory = URL(fileURLWithPath:
            "/System/Volumes/Hardware/FactoryData/System/Library/Caches/com.apple.factorydata",
            isDirectory: true
        )
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        let candidates = entries.filter { entry in
            entry.lastPathComponent.hasPrefix("pcrt-") &&
                (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        guard candidates.count == 1, let url = candidates.first,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }

        let limit = 128 * 1024
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return manufactureDate(in: data)
    }

    // System Information's FactoryShippingSettingTime uses the first certificate in the pcrt IMG4 manifest.
    static func manufactureDate(in data: Data) -> Date? {
        var container = DERReader(remaining: data)
        guard let image = container.take(0x30) else { return nil }
        var imageFields = DERReader(remaining: image)
        guard imageFields.take(0x16) == Data("IMG4".utf8),
              let payload = imageFields.take(0x30), let manifestWrapper = imageFields.take(0xA0) else { return nil }
        var payloadFields = DERReader(remaining: payload)
        guard payloadFields.take(0x16) == Data("IM4P".utf8),
              payloadFields.take(0x16) == Data("pcrt".utf8) else { return nil }

        var wrapper = DERReader(remaining: manifestWrapper)
        guard let manifest = wrapper.take(0x30) else { return nil }
        var manifestFields = DERReader(remaining: manifest)
        guard manifestFields.take(0x16) == Data("IM4M".utf8),
              manifestFields.take(0x02) != nil,  // Version
              manifestFields.take(0x31) != nil,  // Signed properties
              manifestFields.take(0x04) != nil,  // Signature
              let chain = manifestFields.take(0x30) else { return nil }

        var certificates = DERReader(remaining: chain)
        let validityKey = kSecOIDX509V1ValidityNotBefore as String
        guard let encoded = certificates.take(0x30, includingHeader: true),
              let certificate = SecCertificateCreateWithData(nil, encoded as CFData),
              let values = SecCertificateCopyValues(certificate, [validityKey] as CFArray, nil) as? [String: Any],
              let validity = values[validityKey] as? [String: Any],
              let seconds = validity[kSecPropertyKeyValue as String] as? NSNumber else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds.doubleValue)
    }

    private struct DERReader {
        var remaining: Data

        mutating func take(_ tag: UInt8, includingHeader: Bool = false) -> Data? {
            guard remaining.count >= 2, remaining.first == tag else { return nil }
            let marker = Int(remaining[remaining.startIndex + 1])
            var headerLength = 2
            var length = marker
            if marker >= 0x80 {
                let lengthBytes = marker & 0x7F
                guard (1...4).contains(lengthBytes), remaining.count >= headerLength + lengthBytes else { return nil }
                length = remaining.dropFirst(headerLength).prefix(lengthBytes).reduce(0) { ($0 << 8) | Int($1) }
                headerLength += lengthBytes
            }
            guard length <= remaining.count - headerLength else { return nil }
            let item = remaining.prefix(headerLength + length)
            remaining = remaining.dropFirst(item.count)
            return includingHeader ? item : item.dropFirst(headerLength)
        }
    }
}
