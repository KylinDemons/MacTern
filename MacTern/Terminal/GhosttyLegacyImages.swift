import CoreGraphics
import Foundation
import GhosttyVt
import ImageIO

/// Feeds the VT stream through Ghostty and translates complete legacy images into Kitty placements.
final class GhosttyLegacyImages {
    private enum Kind { case sixel, osc }
    private struct Capture {
        let kind: Kind
        var bytes: [UInt8] = []
        var accepted = true

        mutating func append(_ input: UnsafeBufferPointer<UInt8>.SubSequence) {
            guard accepted, bytes.count + input.count <= GhosttyLegacyImages.sequenceLimit else {
                accepted = false
                bytes.removeAll()
                return
            }
            for byte in input {
                if kind == .osc, bytes.count < GhosttyLegacyImages.oscPrefix.count,
                   byte != GhosttyLegacyImages.oscPrefix[bytes.count] {
                    accepted = false
                    bytes.removeAll()
                    return
                }
                bytes.append(byte)
            }
        }
    }

    private static let sequenceLimit = 16 * 1_024 * 1_024
    private static let pixelLimit = 4_000_000
    private static let oscPrefix = Array("1337;File=".utf8)
    private static let dcsStart = GHOSTTY_TERMINAL_BOUNDARY_DCS_START.rawValue
    private static let dcsEnd = GHOSTTY_TERMINAL_BOUNDARY_DCS_END.rawValue
    private static let oscStart = GHOSTTY_TERMINAL_BOUNDARY_OSC_START.rawValue
    private static let oscEnd = GHOSTTY_TERMINAL_BOUNDARY_OSC_END.rawValue
    private static let boundaries = dcsStart | dcsEnd | oscStart | oscEnd

    private var capture: Capture?
    private var waitsForBackslash = false
    private var pending: Capture?
    var palette = TerminalTheme.defaultDark.ansi
    var grid = TerminalGridSize(columns: 80, rows: 24, cellWidth: 8, cellHeight: 16)
    var backingScale: CGFloat = 1

    func write(_ input: UnsafeBufferPointer<UInt8>, to terminal: GhosttyTerminalHandle) {
        guard let base = input.baseAddress else { return }
        var offset = 0
        var stop = GhosttyTerminalWriteStop()
        stop.size = MemoryLayout<GhosttyTerminalWriteStop>.size

        while offset < input.count {
            if waitsForBackslash {
                waitsForBackslash = false
                let previous = pending
                pending = nil
                if input[offset] == 0x5c {
                    ghostty_terminal_vt_write(terminal, base.advanced(by: offset), 1)
                    offset += 1
                    if let previous { display(previous, in: terminal) }
                    continue
                }
            }

            let result = ghostty_terminal_vt_write_until(terminal, base.advanced(by: offset), input.count - offset,
                                                         Self.boundaries, &stop)
            guard result == GHOSTTY_SUCCESS || result == GHOSTTY_NO_VALUE,
                  stop.consumed > 0, stop.consumed <= input.count - offset else { return }
            let end = offset + stop.consumed
            let ended = stop.reached & (Self.dcsEnd | Self.oscEnd) != 0
            if capture != nil {
                capture?.append(input[offset..<(ended ? end - 1 : end)])
            }
            offset = end
            if ended {
                let finished = capture
                capture = nil
                switch stop.end {
                case GHOSTTY_TERMINAL_STRING_END_ST_ESC:
                    waitsForBackslash = true
                    pending = finished
                case GHOSTTY_TERMINAL_STRING_END_BEL:
                    if let finished { display(finished, in: terminal) }
                default: break
                }
            }
            if stop.reached & Self.dcsStart != 0 { capture = Capture(kind: .sixel) }
            if stop.reached & Self.oscStart != 0 { capture = Capture(kind: .osc) }
        }
    }

    private func display(_ capture: Capture, in terminal: GhosttyTerminalHandle) {
        guard capture.accepted, grid.cellWidth > 0, grid.cellHeight > 0 else { return }
        let decoded = switch capture.kind {
        case .sixel: sixel(capture.bytes)
        case .osc: osc(capture.bytes)
        }
        guard let (image, size) = decoded,
              let pixels = resizedRGBA(image, width: size.width, height: size.height) else { return }

        let encoded = pixels.base64EncodedData()
        let rows = (size.height + grid.cellHeight - 1) / grid.cellHeight
        var start = 0
        while start < encoded.count {
            let end = min(start + 4_096, encoded.count)
            let continues = end < encoded.count ? 1 : 0
            let command = start == 0
                ? "\u{1b}_Ga=T,q=2,C=1,z=-1,f=32,s=\(size.width),v=\(size.height),m=\(continues);"
                : "\u{1b}_Gq=2,m=\(continues);"
            var fragment = Data(command.utf8)
            fragment.append(encoded[start..<end])
            fragment.append(contentsOf: [0x1b, 0x5c])
            fragment.withUnsafeBytes {
                ghostty_terminal_vt_write(terminal, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
            }
            start = end
        }

        // Legacy inline images occupy display rows and preserve the starting column.
        let advance = Array(String(repeating: "\u{1b}D", count: rows).utf8)
        advance.withUnsafeBufferPointer { ghostty_terminal_vt_write(terminal, $0.baseAddress, $0.count) }
    }

    private typealias Decoded = (CGImage, (width: Int, height: Int))

    private func sixel(_ bytes: [UInt8]) -> Decoded? {
        guard let command = bytes.firstIndex(where: { !(0x30...0x3b).contains($0) }), bytes[command] == 0x71,
              let image = TerminalSixelImage.decode(bytes[(command + 1)...], palette: palette, pixelLimit: Self.pixelLimit)
        else { return nil }
        let width = min(image.width, grid.columns * grid.cellWidth)
        let height = max(1, image.height * width / image.width)
        return (image, (width, height))
    }

    private func osc(_ bytes: [UInt8]) -> Decoded? {
        guard bytes.starts(with: Self.oscPrefix), let colon = bytes.firstIndex(of: 58) else { return nil }
        var options: [String: String] = [:]
        for field in String(decoding: bytes[Self.oscPrefix.count..<colon], as: UTF8.self).split(separator: ";") {
            let pair = field.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { options[String(pair[0])] = String(pair[1]) }
        }
        guard options["inline"] == "1", let data = Data(base64Encoded: Data(bytes[(colon + 1)...])),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = info[kCGImagePropertyPixelHeight] as? Int, height > 0, width <= Self.pixelLimit / height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }

        let requestedWidth = dimension(options["width"], cell: grid.cellWidth, count: grid.columns)
        let requestedHeight = dimension(options["height"], cell: grid.cellHeight, count: grid.rows)
        let aspect = Double(width) / Double(height)
        var displayWidth = Double(requestedWidth ?? width)
        var displayHeight = Double(requestedHeight ?? height)
        if options["preserveAspectRatio"] != "0" {
            if requestedWidth == nil, requestedHeight != nil { displayWidth = displayHeight * aspect }
            if requestedHeight == nil, requestedWidth != nil { displayHeight = displayWidth / aspect }
            if requestedWidth != nil, requestedHeight != nil {
                displayWidth = min(displayWidth, displayHeight * aspect)
                displayHeight = min(displayHeight, displayWidth / aspect)
            }
        }
        return (image, (Int(max(1, displayWidth.rounded())), Int(max(1, displayHeight.rounded()))))
    }

    private func dimension(_ field: String?, cell: Int, count: Int) -> Int? {
        guard let field, !field.isEmpty else { return nil }
        if field.hasSuffix("%"), let percent = Int(field.dropLast()), (1...100).contains(percent) {
            return max(1, cell * count * percent / 100)
        }
        if field.hasSuffix("px"), let pixels = Int(field.dropLast(2)), (1...4_096).contains(pixels) {
            return Int((CGFloat(pixels) * backingScale).rounded())
        }
        if let cells = Int(field), (1...200).contains(cells) { return cells * cell }
        return nil
    }

    private func resizedRGBA(_ image: CGImage, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0, width <= Self.pixelLimit / height else { return nil }
        var pixels = Data(repeating: 0, count: width * height * 4)
        let success = pixels.withUnsafeMutableBytes { memory -> Bool in
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: memory.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: format) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let rgba = memory.bindMemory(to: UInt8.self)
            for pixel in stride(from: 0, to: rgba.count, by: 4) {
                let alpha = Int(rgba[pixel + 3])
                guard alpha > 0 && alpha < 255 else { continue }
                for offset in 0..<3 {
                    rgba[pixel + offset] = UInt8(clamping: Int(rgba[pixel + offset]) * 255 / alpha)
                }
            }
            return true
        }
        return success ? pixels : nil
    }
}
