import AppKit
import GhosttyVt
import ImageIO

final class GhosttyTerminalImages {
    private var iterator: GhosttyRenderStateImageIterator?
    private var cache: [UInt32: CachedImage] = [:]

    init() {
        _ = Self.registerPNGDecoder
        ghostty_render_state_image_iterator_new(nil, &iterator)
    }

    deinit { ghostty_render_state_image_iterator_free(iterator) }

    struct Placement {
        let image: CGImage
        let rect: CGRect
        let layer: GhosttyImageLayer
    }

    private struct CachedImage {
        let generation: UInt64
        let image: CGImage
    }

    func placements(core: GhosttyTerminal, gridTop: CGFloat, cellSize: CGSize, scale: CGFloat) -> [Placement] {
        guard let graphics = Self.storage(core), let iterator else { cache.removeAll(); return [] }
        var target: GhosttyRenderStateImageIterator? = iterator
        guard ghostty_render_state_get(core.renderState, GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, &target) == GHOSTTY_SUCCESS else {
            cache.removeAll()
            return []
        }

        var result: [Placement] = []
        var visible = Set<UInt32>()
        while ghostty_render_state_image_iterator_next(iterator) {
            var id: UInt32 = 0
            var generation: UInt64 = 0
            var layer = GHOSTTY_IMAGE_LAYER_BELOW_TEXT
            var row: Int32 = 0
            var col: Int32 = 0
            ghostty_render_state_image_get(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_ID, &id)
            ghostty_render_state_image_get(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_GENERATION, &generation)
            guard let image = image(in: graphics, id: id, generation: generation) else { continue }
            visible.insert(id)

            ghostty_render_state_image_get(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_LAYER, &layer)
            ghostty_render_state_image_get(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_ROW, &row)
            ghostty_render_state_image_get(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_COL, &col)

            let source = CGRect(x: pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_X),
                                y: pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_Y),
                                width: pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_WIDTH),
                                height: pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_HEIGHT))
            let displayed: CGImage
            if source == CGRect(x: 0, y: 0, width: image.width, height: image.height) {
                displayed = image
            } else if let cropped = image.cropping(to: source) {
                displayed = cropped
            } else {
                continue
            }

            let width = pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_WIDTH) / scale
            let height = pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_HEIGHT) / scale
            guard width > 0, height > 0 else { continue }
            let x = CGFloat(col) * cellSize.width + pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_X) / scale
            let top = gridTop - CGFloat(row) * cellSize.height - pixels(iterator, GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_Y) / scale
            result.append(Placement(image: displayed, rect: CGRect(x: x, y: top - height, width: width, height: height),
                                    layer: layer))
        }
        cache = cache.filter { visible.contains($0.key) }
        return result
    }

    static func advanceAnimations(core: GhosttyTerminal, now: UInt64) -> UInt64? {
        guard let graphics = storage(core) else { return nil }
        var next: UInt64 = 0
        guard ghostty_kitty_graphics_animation_tick(graphics, now, &next) == GHOSTTY_SUCCESS else { return nil }
        return next
    }

    private static func storage(_ core: GhosttyTerminal) -> GhosttyKittyGraphics? {
        var graphics: GhosttyKittyGraphics?
        guard ghostty_terminal_get(core.handle, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, &graphics) == GHOSTTY_SUCCESS else {
            return nil
        }
        return graphics
    }

    private func pixels(_ iterator: GhosttyRenderStateImageIterator, _ field: GhosttyRenderStateImageData) -> CGFloat {
        var value: UInt32 = 0
        ghostty_render_state_image_get(iterator, field, &value)
        return CGFloat(value)
    }

    private func image(in graphics: GhosttyKittyGraphics, id: UInt32, generation: UInt64) -> CGImage? {
        if let cached = cache[id], cached.generation == generation { return cached.image }
        guard let stored = ghostty_kitty_graphics_image(graphics, id) else { return nil }
        var format = GHOSTTY_KITTY_IMAGE_FORMAT_RGBA
        var width: UInt32 = 0
        var height: UInt32 = 0
        var bytes = GhosttyString()
        guard ghostty_kitty_graphics_image_get(stored, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS, &bytes) == GHOSTTY_SUCCESS,
              let pointer = bytes.ptr else { return nil }
        ghostty_kitty_graphics_image_get(stored, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, &width)
        ghostty_kitty_graphics_image_get(stored, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT, &height)
        ghostty_kitty_graphics_image_get(stored, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, &format)
        let hasAlpha = format == GHOSTTY_KITTY_IMAGE_FORMAT_RGBA
        let channels = hasAlpha ? 4 : 3
        let stride = Int(width) * channels
        guard width > 0, height > 0, bytes.len / Int(height) == stride, bytes.len % Int(height) == 0,
              let provider = CGDataProvider(data: Data(bytes: pointer, count: bytes.len) as CFData),
              let image = CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: channels * 8,
                                  bytesPerRow: stride, space: Self.colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: hasAlpha ? CGImageAlphaInfo.last.rawValue : CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        cache[id] = CachedImage(generation: generation, image: image)
        return image
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let registerPNGDecoder: Void = {
        let decode: GhosttySysDecodePngFn = { _, allocator, data, count, output in
            guard let data, let output,
                  let source = CGImageSourceCreateWithData(Data(bytes: data, count: count) as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0, width <= 8_192,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0, height <= 8_192,
                  width * height <= 10_000_000 / 4,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }

            let bytes = width * height * 4
            guard let buffer = ghostty_alloc(allocator, bytes) else { return false }
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: buffer, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: GhosttyTerminalImages.colorSpace, bitmapInfo: info) else {
                ghostty_free(allocator, buffer, bytes)
                return false
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            for pixel in stride(from: 0, to: bytes, by: 4) {
                let alpha = Int(buffer[pixel + 3])
                guard alpha > 0, alpha < 255 else { continue }
                for channel in 0..<3 {
                    buffer[pixel + channel] = UInt8(clamping: (Int(buffer[pixel + channel]) * 255 + alpha / 2) / alpha)
                }
            }
            output.pointee = GhosttySysImage(width: UInt32(width), height: UInt32(height), data: buffer, data_len: bytes)
            return true
        }
        ghostty_sys_set(GHOSTTY_SYS_OPT_DECODE_PNG, unsafeBitCast(decode, to: UnsafeRawPointer.self))
    }()
}
