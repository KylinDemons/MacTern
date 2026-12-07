import AppKit
import OpenGL.GL
import OSLog
import QuartzCore

/// Displays top-down BGRA frames in a layer that never takes input from its host view.
#if compiler(>=6.4)
@diagnose(DeprecatedDeclaration, as: ignored, reason: "Probe the OpenGL compatibility backend at runtime.")
#endif
@MainActor
final class OpenGLFrameView: NSView {
    private static let pixelFormat: CGLPixelFormatObj? = {
        let attributes: [CGLPixelFormatAttribute] = [
            kCGLPFAAccelerated, kCGLPFANoRecovery,
            kCGLPFAColorSize, CGLPixelFormatAttribute(24),
            kCGLPFAAlphaSize, CGLPixelFormatAttribute(8), CGLPixelFormatAttribute(0)
        ]
        var format: CGLPixelFormatObj?
        var count: GLint = 0
        guard CGLChoosePixelFormat(attributes, &format, &count) == kCGLNoError, let format else { return nil }
        var context: CGLContextObj?
        guard CGLCreateContext(format, nil, &context) == kCGLNoError, let context else {
            CGLReleasePixelFormat(format)
            return nil
        }
        CGLReleaseContext(context)
        return format
    }()

    private let presentation: OpenGLFrameLayer
    private var firstFrameCheck: Task<Void, Never>?
    var onFailure: (() -> Void)?

    static var isSupported: Bool { pixelFormat != nil }

    init?(opaque: Bool) {
        guard let format = Self.pixelFormat else { return nil }
        presentation = OpenGLFrameLayer(format: format, opaque: opaque)
        super.init(frame: .zero)
        layer = presentation
        wantsLayer = true
        presentation.onFailure = { [weak self] in self?.fail() }
    }

    required init?(coder: NSCoder) { fatalError("OpenGLFrameView is created programmatically") }

    override var isOpaque: Bool { presentation.isOpaque }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        presentation.contentsScale = window?.backingScaleFactor ?? 1
        presentation.setNeedsDisplay()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        viewDidChangeBackingProperties()
    }

    func present(_ frame: Data, width: Int, height: Int) {
        presentation.update(frame, width: width, height: height)
        requestFrame()
    }

    func presentBitmap(bounds: CGRect, dirtyRect: CGRect, draw: (CGContext, CGRect) -> Void) {
        let scale = window?.backingScaleFactor ?? 1
        guard presentation.updateBitmap(bounds: bounds, scale: scale, dirtyRect: dirtyRect, draw: draw) else {
            fail()
            return
        }
        requestFrame()
    }

    private func requestFrame() {
        presentation.setNeedsDisplay()
        guard firstFrameCheck == nil, !presentation.hasRendered else { return }
        firstFrameCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            firstFrameCheck = nil
            guard !presentation.hasRendered, let window, window.occlusionState.contains(.visible),
                  !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
            fail()
        }
    }

    private func fail() {
        guard let onFailure else { return }
        self.onFailure = nil
        Task { @MainActor in onFailure() }
    }

    deinit { firstFrameCheck?.cancel() }
}

#if compiler(>=6.4)
@diagnose(DeprecatedDeclaration, as: ignored, reason: "Present frames using the OpenGL compatibility backend.")
#endif
private final class OpenGLFrameLayer: CAOpenGLLayer, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.mactern.MacTern", category: "OpenGLRendering")

    private let format: CGLPixelFormatObj
    private let lock = NSLock()
    private var bitmap: CGContext?
    private var bitmapScale: CGFloat = 0
    private var pixels: Data?
    private var width = 0
    private var height = 0
    private var dirtyRows: Range<Int>?
    private var texture: GLuint = 0
    private var textureWidth = 0
    private var textureHeight = 0
    private var rendered = false
    var onFailure: (@MainActor @Sendable () -> Void)?

    var hasRendered: Bool { lock.withLock { rendered } }

    init(format: CGLPixelFormatObj, opaque: Bool) {
        self.format = format
        super.init()
        isOpaque = opaque
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        needsDisplayOnBoundsChange = true
    }

    override init(layer: Any) {
        format = (layer as! OpenGLFrameLayer).format
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("OpenGLFrameLayer is created programmatically") }

    func update(_ data: Data, width: Int, height: Int) {
        lock.withLock {
            pixels = data
            self.width = width
            self.height = height
            dirtyRows = 0..<height
        }
    }

    @MainActor
    func updateBitmap(bounds: CGRect, scale: CGFloat, dirtyRect: CGRect, draw: (CGContext, CGRect) -> Void) -> Bool {
        guard !bounds.isEmpty else { return true }
        let width = Int(ceil(bounds.width * scale))
        let height = Int(ceil(bounds.height * scale))
        return lock.withLock {
            let resized = bitmap == nil || width != self.width || height != self.height || scale != bitmapScale
            if resized {
                guard width <= 16384, height <= 16384, width * height <= 32 * 1024 * 1024,
                      let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: colorspace ?? CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                                CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
                self.bitmap = bitmap
                bitmapScale = scale
                self.width = width
                self.height = height
                dirtyRows = nil
            }
            guard let bitmap else { return false }
            let rect = resized ? bounds : dirtyRect.intersection(bounds)
            guard !rect.isEmpty else { return true }
            let bottom = max(0, Int(floor(rect.minY * scale)))
            let top = min(height, Int(ceil(rect.maxY * scale)))
            let band = CGRect(x: 0, y: CGFloat(bottom) / scale, width: bounds.width,
                              height: CGFloat(top - bottom) / scale)
            bitmap.saveGState()
            bitmap.scaleBy(x: scale, y: scale)
            bitmap.clip(to: band)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
            draw(bitmap, band)
            NSGraphicsContext.restoreGraphicsState()
            bitmap.restoreGState()
            let rows = (height - top)..<(height - bottom)
            let pending = dirtyRows ?? rows
            dirtyRows = min(rows.lowerBound, pending.lowerBound)..<max(rows.upperBound, pending.upperBound)
            return true
        }
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        CGLRetainPixelFormat(format)
    }

    override func releaseCGLContext(_ context: CGLContextObj) {
        lock.withLock {
            texture = 0
            textureWidth = 0
            textureHeight = 0
        }
        super.releaseCGLContext(context)
    }

    override func draw(inCGLContext context: CGLContextObj, pixelFormat: CGLPixelFormatObj,
                       forLayerTime time: CFTimeInterval, displayTime: UnsafePointer<CVTimeStamp>?) {
        let previous = CGLGetCurrentContext()
        guard CGLSetCurrentContext(context) == kCGLNoError else {
            reportFailure()
            return
        }
        defer { CGLSetCurrentContext(previous) }

        let success = lock.withLock {
            guard width > 0, height > 0 else { return true }
            if texture == 0 { glGenTextures(1, &texture) }
            guard texture != 0 else { return false }
            glBindTexture(GLenum(GL_TEXTURE_2D), texture)
            if textureWidth != width || textureHeight != height {
                uploadTexture()
            } else if let dirtyRows {
                uploadRows(dirtyRows)
            }
            glDisable(GLenum(GL_BLEND))
            glDisable(GLenum(GL_DEPTH_TEST))
            glEnable(GLenum(GL_TEXTURE_2D))
            glColor4f(1, 1, 1, 1)
            glBegin(GLenum(GL_TRIANGLE_STRIP))
            glTexCoord2f(0, 0)
            glVertex2f(-1, 1)
            glTexCoord2f(0, 1)
            glVertex2f(-1, -1)
            glTexCoord2f(1, 0)
            glVertex2f(1, 1)
            glTexCoord2f(1, 1)
            glVertex2f(1, -1)
            glEnd()
            let error = glGetError()
            guard error == GLenum(GL_NO_ERROR) else {
                Self.log.error("OpenGL frame failed with error \(error)")
                return false
            }
            if !rendered, let renderer = glGetString(GLenum(GL_RENDERER)) {
                let name = String(cString: renderer)
                Self.log.info("Presented first OpenGL frame on \(name, privacy: .public)")
            }
            rendered = true
            dirtyRows = nil
            return true
        }
        super.draw(inCGLContext: context, pixelFormat: pixelFormat, forLayerTime: time, displayTime: displayTime)
        if !success { reportFailure() }
    }

    private func uploadTexture() {
        let target = GLenum(GL_TEXTURE_2D)
        glTexParameteri(target, GLenum(GL_TEXTURE_MIN_FILTER), GL_NEAREST)
        glTexParameteri(target, GLenum(GL_TEXTURE_MAG_FILTER), GL_NEAREST)
        glTexParameteri(target, GLenum(GL_TEXTURE_WRAP_S), GL_CLAMP_TO_EDGE)
        glTexParameteri(target, GLenum(GL_TEXTURE_WRAP_T), GL_CLAMP_TO_EDGE)
        withPixels { data in
            glTexImage2D(target, 0, isOpaque ? GL_RGB8 : GL_RGBA8, GLsizei(width), GLsizei(height), 0,
                         GLenum(GL_BGRA), GLenum(GL_UNSIGNED_BYTE), data)
        }
        textureWidth = width
        textureHeight = height
    }

    private func uploadRows(_ rows: Range<Int>) {
        withPixels { data in
            glTexSubImage2D(GLenum(GL_TEXTURE_2D), 0, 0, GLint(rows.lowerBound), GLsizei(width),
                            GLsizei(rows.count), GLenum(GL_BGRA), GLenum(GL_UNSIGNED_BYTE),
                            data.advanced(by: rows.lowerBound * width * 4))
        }
    }

    private func withPixels(_ body: (UnsafeRawPointer) -> Void) {
        if let data = bitmap?.data {
            body(data)
        } else {
            pixels?.withUnsafeBytes { if let data = $0.baseAddress { body(data) } }
        }
    }

    private func reportFailure() {
        Task { @MainActor [weak self] in self?.onFailure?() }
    }
}
