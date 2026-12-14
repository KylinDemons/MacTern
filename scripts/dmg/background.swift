import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

let width: CGFloat = 660
let height: CGFloat = 330
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255,
            alpha: alpha)
}

func gradient(_ context: CGContext, colors: [CGColor], from: CGPoint, to: CGPoint) {
    let stops = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    context.drawLinearGradient(stops, start: from, end: to,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func line(_ text: String, size: CGFloat, weight: NSFont.Weight, ink: UInt32) -> CTLine {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: NSColor(cgColor: color(ink))!,
    ]
    return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
}

func draw(_ line: CTLine, in context: CGContext, x: CGFloat, baseline: CGFloat) {
    context.saveGState()
    context.translateBy(x: x, y: baseline)
    context.scaleBy(x: 1, y: -1)
    context.textMatrix = .identity
    context.textPosition = .zero
    CTLineDraw(line, context)
    context.restoreGState()
}

func stroke(_ context: CGContext, _ points: [CGPoint], ink: CGColor, width: CGFloat) {
    context.setStrokeColor(ink)
    context.setLineWidth(width)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.addLines(between: points)
    context.strokePath()
}

func paint(_ context: CGContext) {
    gradient(context, colors: [color(0xF8FCFF), color(0xEAF5FC)],
             from: CGPoint(x: 120, y: 114), to: CGPoint(x: 570, y: height))

    context.saveGState()
    context.clip(to: CGRect(x: 0, y: 0, width: width, height: 112))
    gradient(context, colors: [color(0x0A1C34), color(0x0B304C), color(0x085465)],
             from: CGPoint(x: 0, y: 20), to: CGPoint(x: width, y: 135))

    // Fine lines follow the upward sweep of the wing in the MacTern icon.
    for index in 0..<8 {
        let offset = CGFloat(index) * 11
        context.beginPath()
        context.move(to: CGPoint(x: 328 + offset, y: 139))
        context.addCurve(to: CGPoint(x: 676, y: -36 + offset),
                         control1: CGPoint(x: 500 + offset, y: 84),
                         control2: CGPoint(x: 550 + offset, y: 4 + offset))
        context.setStrokeColor(color(0x79DCF4, alpha: 0.13))
        context.setLineWidth(0.7)
        context.strokePath()
    }

    let title = line("Drag MacTern to Applications", size: 22, weight: .semibold, ink: 0xF0F9FF)
    let textWidth = CGFloat(CTLineGetTypographicBounds(title, nil, nil, nil))
    let promptSize: CGFloat = 38
    let titleGap: CGFloat = 14
    let start = (width - promptSize - titleGap - textWidth) / 2
    let prompt = CGPath(roundedRect: CGRect(x: start, y: 37, width: promptSize, height: promptSize),
                        cornerWidth: 11, cornerHeight: 11, transform: nil)
    context.addPath(prompt)
    context.setFillColor(color(0x61D8F4, alpha: 0.13))
    context.setStrokeColor(color(0xB1EFFF, alpha: 0.28))
    context.setLineWidth(1)
    context.drawPath(using: .fillStroke)
    let promptColor = color(0xABEAFF)
    stroke(context, [CGPoint(x: start + 10, y: 50), CGPoint(x: start + 16, y: 55),
                     CGPoint(x: start + 10, y: 60)], ink: promptColor, width: 1.8)
    stroke(context, [CGPoint(x: start + 20, y: 60), CGPoint(x: start + 27, y: 60)],
           ink: promptColor, width: 1.8)
    draw(title, in: context, x: start + promptSize + titleGap, baseline: 64)
    context.restoreGState()

    context.setFillColor(color(0x48ADC9))
    context.fill(CGRect(x: 0, y: 112, width: width, height: 1))

    let arrowColor = color(0x177AA3)
    stroke(context, [CGPoint(x: 311, y: 204), CGPoint(x: 348, y: 204)], ink: arrowColor, width: 2.7)
    stroke(context, [CGPoint(x: 336, y: 192), CGPoint(x: 348, y: 204),
                     CGPoint(x: 336, y: 216)], ink: arrowColor, width: 2.7)
}

for scale in [1, 2] {
    let context = CGContext(data: nil, width: Int(width) * scale, height: Int(height) * scale,
                            bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.translateBy(x: 0, y: height * CGFloat(scale))
    context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
    paint(context)

    let filename = scale == 1 ? "background.png" : "background@2x.png"
    let parent = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let url = parent.appendingPathComponent(filename)
    let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(output, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(output))
}
