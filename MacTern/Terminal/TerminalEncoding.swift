import CoreFoundation
import Darwin
import Foundation

enum TerminalEncoding: String, CaseIterable {
    case utf8 = "UTF-8"
    case gb18030 = "GB18030"
    case gbk = "GBK"
    case big5 = "BIG5"
    case shiftJIS = "CP932"
    case eucJP = "EUC-JP"
    case eucKR = "EUC-KR"
    case latin1 = "ISO-8859-1"
    case windows1252 = "WINDOWS-1252"
    case koi8R = "KOI8-R"

    var title: String {
        switch self {
        case .utf8: "Unicode (UTF-8)"
        case .big5: "Big5"
        case .shiftJIS: "Shift JIS (Windows-31J)"
        case .windows1252: "Windows-1252"
        default: rawValue
        }
    }

    var localCharacterLocale: String? {
        switch self {
        case .utf8, .windows1252: nil
        case .gb18030: "zh_CN.GB18030"
        case .gbk: "zh_CN.GBK"
        case .big5: "zh_TW.Big5"
        case .shiftJIS: "ja_JP.SJIS"
        case .eucJP: "ja_JP.eucJP"
        case .eucKR: "ko_KR.eucKR"
        case .latin1: "en_US.ISO8859-1"
        case .koi8R: "ru_RU.KOI8-R"
        }
    }
}

final class TerminalTranscoder {
    enum Direction { case input, output }

    private static let replacement: [UInt8] = [0xef, 0xbf, 0xbd]
    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))

    private let descriptor: iconv_t?
    private let direction: Direction
    private var pending: [UInt8] = []

    init?(encoding: TerminalEncoding, direction: Direction) {
        guard encoding != .utf8 else { return nil }
        if encoding == .gb18030 {
            // The macOS iconv conversion does not cover supplementary characters in GB18030.
            descriptor = nil
        } else {
            let legacy = encoding.rawValue
            let descriptor = direction == .input ? iconv_open(legacy, "UTF-8") : iconv_open("UTF-8", legacy)
            guard let descriptor, UInt(bitPattern: descriptor) != .max else { return nil }
            self.descriptor = descriptor
        }
        self.direction = direction
    }

    deinit { if let descriptor { iconv_close(descriptor) } }

    func convert(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        guard !bytes.isEmpty else { return [] }
        if pending.isEmpty, bytes.allSatisfy({ $0 < 0x80 }) { return bytes }

        var input = pending
        input.append(contentsOf: bytes)
        pending = []
        guard let descriptor else { return convertGB18030(input) }
        // All supported encodings are stateless and use at most four bytes per scalar.
        var output = [UInt8](repeating: 0, count: input.count * 4)
        let written = input.withUnsafeMutableBytes { inputBuffer in
            output.withUnsafeMutableBytes { outputBuffer in
                var source = inputBuffer.bindMemory(to: CChar.self).baseAddress
                var destination = outputBuffer.bindMemory(to: CChar.self).baseAddress
                var remaining = inputBuffer.count
                var available = outputBuffer.count
                while remaining > 0 {
                    let result = iconv(descriptor, &source, &remaining, &destination, &available)
                    guard result == -1, let invalid = source, let target = destination else { break }
                    if direction == .output, errno == EINVAL {
                        pending = UnsafeBufferPointer(start: invalid, count: remaining).map(UInt8.init(bitPattern:))
                        break
                    }

                    let replacement: [UInt8] = direction == .input ? [0x3f] : Self.replacement
                    for (offset, byte) in replacement.enumerated() { target[offset] = CChar(bitPattern: byte) }
                    destination = target.advanced(by: replacement.count)
                    available -= replacement.count

                    var skipped = 1
                    if direction == .input {
                        // The source is Swift text. Skip the rest of the unrepresentable UTF-8 scalar.
                        while skipped < remaining, UInt8(bitPattern: invalid[skipped]) & 0xc0 == 0x80 { skipped += 1 }
                    }
                    source = invalid.advanced(by: skipped)
                    remaining -= skipped
                }
                return outputBuffer.count - available
            }
        }
        return output.prefix(written)
    }

    func finish() -> ArraySlice<UInt8> {
        guard !pending.isEmpty else { return [] }
        pending = []
        return Self.replacement[...]
    }

    private func convertGB18030(_ bytes: [UInt8]) -> ArraySlice<UInt8> {
        if direction == .input {
            let text = String(decoding: bytes, as: UTF8.self)
            return Array(text.data(using: Self.gb18030, allowLossyConversion: true) ?? Data([0x3f]))[...]
        }
        if let text = String(data: Data(bytes), encoding: Self.gb18030) { return Array(text.utf8)[...] }

        // A read usually ends mid-character with the rest of the chunk intact.
        for length in 1...min(3, bytes.count) {
            let suffix = bytes.suffix(length)
            if Self.gb18030SequenceLength(suffix) > length,
               let text = String(data: Data(bytes.dropLast(length)), encoding: Self.gb18030) {
                pending = Array(suffix)
                return Array(text.utf8)[...]
            }
        }

        // Foundation takes complete characters. Keep an incomplete two- or four-byte sequence for the next read.
        var output: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let first = bytes[index]
            if first < 0x80 {
                output.append(first)
                index += 1
                continue
            }
            let end = index + Self.gb18030SequenceLength(bytes[index...])
            guard end <= bytes.count else {
                pending = Array(bytes[index...])
                break
            }
            if let character = String(data: Data(bytes[index..<end]), encoding: Self.gb18030) {
                output.append(contentsOf: character.utf8)
                index = end
            } else {
                output.append(contentsOf: Self.replacement)
                index += 1
            }
        }
        return output[...]
    }

    private static func gb18030SequenceLength(_ bytes: ArraySlice<UInt8>) -> Int {
        let index = bytes.startIndex
        let leadBytes: ClosedRange<UInt8> = 0x81...0xfe
        let digits: ClosedRange<UInt8> = 0x30...0x39
        guard leadBytes.contains(bytes[index]) else { return 1 }
        guard bytes.count > 1, digits.contains(bytes[index + 1]) else { return 2 }
        if bytes.count > 2, !leadBytes.contains(bytes[index + 2]) { return 1 }
        if bytes.count > 3, !digits.contains(bytes[index + 3]) { return 1 }
        return 4
    }
}
