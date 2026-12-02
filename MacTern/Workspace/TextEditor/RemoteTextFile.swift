import CoreFoundation
import Foundation

final class RemoteTextFileCache: Sendable {
    private let directory: URL
    let original: URL
    let edited: URL

    init() throws {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        let root = caches.appendingPathComponent("com.mactern.MacTern/TextEditor", isDirectory: true)
        directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        original = directory.appendingPathComponent("original")
        edited = directory.appendingPathComponent("edited")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func export(_ file: URL, to destination: URL) throws {
        // Keep the export atomic even when copying a large, unmodified file.
        let manager = FileManager.default
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".mactern-\(UUID().uuidString).part")
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: file, to: temporary)
        let error = temporary.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                rename(source, target) == 0 ? nil : POSIXErrorCode(rawValue: errno) ?? .EIO
            }
        }
        if let error { throw POSIXError(error) }
    }
}

struct RemoteTextFile: Sendable {
    static let warningSize: UInt64 = 2 * 1024 * 1024
    static let editingLimit: UInt64 = 20 * 1024 * 1024

    struct Format: Sendable {
        let encoding: String.Encoding
        let marker: Data
        let lineEnding: String

        func encode(_ text: String) -> Data? {
            let contents = lineEnding == "\n" ? text : text.replacingOccurrences(of: "\n", with: lineEnding)
            return contents.data(using: encoding).map { marker + $0 }
        }

        var utf8: Format { Format(encoding: .utf8, marker: Data(), lineEnding: lineEnding) }
    }

    let text: String
    let format: Format
    let size: UInt64
    let requiresBinaryConfirmation: Bool
    var isPreview: Bool { size > Self.editingLimit }

    static func load(_ url: URL) throws -> Self {
        guard let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw CocoaError(.fileReadUnknown)
        }
        let size = UInt64(fileSize)
        let isPreview = size > editingLimit
        let data: Data
        if isPreview {
            let source = try FileHandle(forReadingFrom: url)
            defer { try? source.close() }
            data = try source.read(upToCount: Int(warningSize)) ?? Data()
        } else {
            data = try Data(contentsOf: url)
        }
        let decoded = decode(data, partial: isPreview)
        let raw = decoded?.text ?? String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\0", with: "\u{2400}")
        let lineEnding = uniformLineEnding(in: raw)
        let text = lineEnding == "\n" ? raw : raw.replacingOccurrences(of: lineEnding, with: "\n")
        return Self(text: text, format: Format(encoding: decoded?.encoding ?? .utf8,
                                               marker: decoded?.marker ?? Data(), lineEnding: lineEnding),
                    size: size, requiresBinaryConfirmation: decoded == nil)
    }

    private static let markers: [(Data, String.Encoding)] = [
        (Data([0x00, 0x00, 0xFE, 0xFF]), .utf32BigEndian),
        (Data([0xFF, 0xFE, 0x00, 0x00]), .utf32LittleEndian),
        (Data([0xEF, 0xBB, 0xBF]), .utf8),
        (Data([0xFE, 0xFF]), .utf16BigEndian),
        (Data([0xFF, 0xFE]), .utf16LittleEndian)
    ]

    private static let binarySignatures: [Data] = [
        Data([0x7F, 0x45, 0x4C, 0x46]), // ELF
        Data([0x89, 0x50, 0x4E, 0x47]), // PNG
        Data([0xFF, 0xD8, 0xFF]), // JPEG
        Data([0x1F, 0x8B]), // gzip
        Data([0x50, 0x4B, 0x03, 0x04]), // ZIP
        Data("bplist00".utf8),
        Data("%PDF-".utf8)
    ]

    private static func decode(_ data: Data, partial: Bool) -> (text: String, encoding: String.Encoding, marker: Data)? {
        guard !binarySignatures.contains(where: { data.starts(with: $0) }) else { return nil }
        if let (marker, encoding) = markers.first(where: { data.starts(with: $0.0) }) {
            return decode(data.dropFirst(marker.count), as: encoding, partial: partial)
                .map { ($0, encoding, marker) }
        }
        if let text = decode(data, as: .utf8, partial: partial) { return (text, .utf8, Data()) }

        let sample = Array(data.prefix(4096))
        let pairs = sample.count / 2
        if pairs >= 2 {
            let firstZeros = stride(from: 0, to: pairs * 2, by: 2).count { sample[$0] == 0 }
            let secondZeros = stride(from: 1, to: pairs * 2, by: 2).count { sample[$0] == 0 }
            if max(firstZeros, secondZeros) * 4 >= pairs, min(firstZeros, secondZeros) * 8 < pairs {
                let encoding: String.Encoding = firstZeros > secondZeros ? .utf16BigEndian : .utf16LittleEndian
                if let text = decode(data, as: encoding, partial: partial) { return (text, encoding, Data()) }
            }
        }

        // Restrict legacy detection to common encodings, and require a lossless decode.
        guard data.prefix(4096).allSatisfy({ $0 >= 32 || [9, 10, 12, 13, 27].contains($0) }) else { return nil }
        let encodings = [CFStringEncodings.GB_18030_2000, .big5, .shiftJIS, .EUC_KR].map {
            CFStringConvertEncodingToNSStringEncoding(CFStringEncoding($0.rawValue))
        }
        var lossy = ObjCBool(false)
        let detected = NSString.stringEncoding(for: data, encodingOptions: [
            .suggestedEncodingsKey: encodings.map { NSNumber(value: $0) },
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: false
        ], convertedString: nil, usedLossyConversion: &lossy)
        guard !lossy.boolValue, encodings.contains(detected) else { return nil }
        let encoding = String.Encoding(rawValue: detected)
        return decode(data, as: encoding, partial: partial).map { ($0, encoding, Data()) }
    }

    private static func decode(_ bytes: Data, as encoding: String.Encoding, partial: Bool) -> String? {
        for trailing in 0...min(partial ? 3 : 0, bytes.count) {
            guard let text = String(data: bytes.dropLast(trailing), encoding: encoding) else { continue }
            let hasControls = text.unicodeScalars.contains {
                ($0.value < 32 && ![9, 10, 12, 13, 27].contains($0.value))
                    || (127...159).contains($0.value)
            }
            return hasControls ? nil : text
        }
        return nil
    }

    private static func uniformLineEnding(in text: String) -> String {
        var previousWasCR = false
        var sawCRLF = false
        var sawCR = false
        var sawLF = false
        for byte in text.utf8 {
            if previousWasCR, byte != 10 { sawCR = true }
            if byte == 10 {
                if previousWasCR { sawCRLF = true } else { sawLF = true }
            }
            previousWasCR = byte == 13
        }
        if previousWasCR { sawCR = true }
        if sawCRLF, !sawLF, !sawCR { return "\r\n" }
        if sawCR, !sawLF, !sawCRLF { return "\r" }
        return "\n"
    }
}
