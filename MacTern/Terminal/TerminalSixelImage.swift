import CoreGraphics
import Foundation

/// Decodes the bitmap part of a Sixel DCS into an RGBA image.
struct TerminalSixelImage {
    private static let dimensionLimit = 8_192

    static func decode(_ bytes: ArraySlice<UInt8>, palette: [TerminalColor], pixelLimit: Int) -> CGImage? {
        var width = 0
        var height = 0
        guard scan(bytes, raster: { width = max(width, $0); height = max(height, $1) },
                   color: { _ in }, band: { x, y, repeats, bits in
            width = max(width, x + repeats)
            if bits != 0 { height = max(height, y + 8 - bits.leadingZeroBitCount) }
        }),
              width > 0, height > 0, width <= dimensionLimit, height <= dimensionLimit,
              width <= pixelLimit / height else { return nil }

        var colors: [Int: UInt32] = [:]
        var ink = 15
        var rgba = Data(repeating: 0, count: width * height * 4)
        let parsed = rgba.withUnsafeMutableBytes { buffer in
            let pixels = buffer.bindMemory(to: UInt8.self)
            return scan(bytes, raster: { _, _ in }, color: { values in
                guard let index = values.first else { return }
                ink = index
                if values.count == 5 {
                    colors[index] = colorValue(format: values[1], a: values[2], b: values[3], c: values[4])
                }
            }, band: { x, y, repeats, bits in
                let color = colors[ink] ?? (palette.indices.contains(ink) ? palette[ink].rgba : 0)
                for row in 0..<6 where bits & (1 << row) != 0 {
                    let start = ((y + row) * width + x) * 4
                    for offset in stride(from: start, to: start + repeats * 4, by: 4) {
                        pixels[offset] = UInt8(truncatingIfNeeded: color >> 24)
                        pixels[offset + 1] = UInt8(truncatingIfNeeded: color >> 16)
                        pixels[offset + 2] = UInt8(truncatingIfNeeded: color >> 8)
                        pixels[offset + 3] = UInt8(truncatingIfNeeded: color)
                    }
                }
            })
        }
        guard parsed, let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func scan(_ bytes: ArraySlice<UInt8>, raster: (Int, Int) -> Void,
                             color: ([Int]) -> Void, band: (Int, Int, Int, UInt8) -> Void) -> Bool {
        var position = bytes.startIndex
        var x = 0
        var y = 0
        var repeatCount = 1

        func number() -> Int? {
            guard position < bytes.endIndex, (48...57).contains(bytes[position]) else { return nil }
            var value = 0
            while position < bytes.endIndex, (48...57).contains(bytes[position]) {
                value = min(dimensionLimit + 1, value * 10 + Int(bytes[position] - 48))
                position += 1
            }
            return value
        }

        func parameters() -> [Int] {
            guard let first = number() else { return [] }
            var result = [first]
            while position < bytes.endIndex, bytes[position] == 59 {
                position += 1
                if result.count < 6 {
                    result.append(number() ?? 0)
                } else {
                    _ = number()
                }
            }
            return result
        }

        while position < bytes.endIndex {
            let byte = bytes[position]
            position += 1
            switch byte {
            case 33: repeatCount = max(1, number() ?? 1)
            case 34:
                let values = parameters()
                if values.count >= 4 { raster(values[2], values[3]) }
            case 35: color(parameters())
            case 36: x = 0
            case 45:
                x = 0
                y += 6
                guard y <= dimensionLimit else { return false }
            case 63...126:
                guard x + repeatCount <= dimensionLimit else { return false }
                band(x, y, repeatCount, byte - 63)
                x += repeatCount
                repeatCount = 1
            default: continue
            }
        }
        return true
    }

    private static func colorValue(format: Int, a: Int, b: Int, c: Int) -> UInt32? {
        func component(_ value: Double) -> UInt32 { UInt32(min(1, max(0, value)) * 255) }

        let r: Double
        let g: Double
        let bValue: Double
        switch format {
        case 2:
            (r, g, bValue) = (Double(a) / 100, Double(b) / 100, Double(c) / 100)
        case 1:
            let hue = (min(360, a) + 240) % 360
            let lightness = Double(min(100, b)) / 100
            let saturation = Double(min(100, c)) / 100
            let chroma = (1 - abs(2 * lightness - 1)) * saturation
            let secondary = chroma * (1 - abs((Double(hue) / 60).truncatingRemainder(dividingBy: 2) - 1))
            let base = lightness - chroma / 2
            let rgb: (Double, Double, Double) = switch hue / 60 {
            case 0: (chroma, secondary, 0)
            case 1: (secondary, chroma, 0)
            case 2: (0, chroma, secondary)
            case 3: (0, secondary, chroma)
            case 4: (secondary, 0, chroma)
            default: (chroma, 0, secondary)
            }
            (r, g, bValue) = (rgb.0 + base, rgb.1 + base, rgb.2 + base)
        default: return nil
        }
        return (component(r) << 24) | (component(g) << 16) | (component(bValue) << 8) | 255
    }
}

private extension TerminalColor {
    var rgba: UInt32 { UInt32(red) << 24 | UInt32(green) << 16 | UInt32(blue) << 8 | 255 }
}
