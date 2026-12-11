import AppKit
import MetalKit
import OSLog

@MainActor
final class MetalFrameView: MTKView, MTKViewDelegate {
    private struct Renderer {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
    }

    private static let log = Logger(subsystem: "com.mactern.MacTern", category: "MetalFrame")
    private static let renderer: Renderer? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: shader, options: nil)
            guard let vertex = library.makeFunction(name: "frameVertex"),
                  let fragment = library.makeFunction(name: "frameFragment") else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "MacTern bitmap presentation"
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            return Renderer(device: device, queue: queue, pipeline: try device.makeRenderPipelineState(descriptor: descriptor))
        } catch {
            log.error("Could not initialize Metal presentation: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }()

    private let renderer: Renderer
    private struct Frame {
        let data: Data
        let width: Int
        let height: Int
    }

    private let presentsOpaque: Bool
    private var latestFrame: Frame?
    private var texture: MTLTexture?
    private var needsUpload = false
    private var inFlight = false
    private var redrawAfterCompletion = false
    private var hasRenderedFrame = false
    private var firstFrameCheck: Task<Void, Never>?
    var onFailure: (() -> Void)?

    static func make(opaque: Bool = true) -> MetalFrameView? {
        renderer.map { MetalFrameView(renderer: $0, opaque: opaque) }
    }

    private init(renderer: Renderer, opaque: Bool) {
        self.renderer = renderer
        self.presentsOpaque = opaque
        super.init(frame: .zero, device: renderer.device)
        colorPixelFormat = .bgra8Unorm
        layer?.isOpaque = opaque
        isPaused = true
        enableSetNeedsDisplay = true
        delegate = self
    }

    required init(coder: NSCoder) {
        fatalError("MetalFrameView is created programmatically")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var isOpaque: Bool { presentsOpaque }

    func presentBitmap(bounds: CGRect, draw: (CGContext, CGRect) -> Void) {
        guard !bounds.isEmpty else { return }
        let scale = window?.backingScaleFactor ?? 1
        let width = Int(ceil(bounds.width * scale))
        let height = Int(ceil(bounds.height * scale))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard width <= 16_384, height <= 16_384, width * height <= 32 * 1024 * 1024,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: format),
              let pixels = context.data else { return fallBack() }
        context.scaleBy(x: scale, y: scale)
        draw(context, bounds)
        present(Data(bytes: pixels, count: width * height * 4), width: width, height: height)
    }

    func present(_ data: Data, width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        latestFrame = Frame(data: data, width: width, height: height)
        needsUpload = true
        needsDisplay = true
        guard firstFrameCheck == nil, !hasRenderedFrame else { return }
        firstFrameCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            firstFrameCheck = nil
            guard !hasRenderedFrame, let window, window.occlusionState.contains(.visible),
                  !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
            Self.log.error("Metal did not render its first frame")
            fallBack()
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsDisplay = true
    }

    func draw(in view: MTKView) {
        guard onFailure != nil, let frame = latestFrame else { return }
        // Keep the texture unmodified while the GPU samples it. New frames replace the pending frame.
        guard !inFlight else {
            redrawAfterCompletion = true
            return
        }
        if needsUpload {
            if texture?.width != frame.width || texture?.height != frame.height {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: frame.width, height: frame.height, mipmapped: false)
                descriptor.usage = .shaderRead
                descriptor.storageMode = renderer.device.hasUnifiedMemory ? .shared : .managed
                texture = renderer.device.makeTexture(descriptor: descriptor)
            }
            guard let texture else { return fallBack() }
            frame.data.withUnsafeBytes { pixels in
                if let baseAddress = pixels.baseAddress {
                    texture.replace(region: MTLRegionMake2D(0, 0, frame.width, frame.height), mipmapLevel: 0,
                                    withBytes: baseAddress, bytesPerRow: frame.width * 4)
                }
            }
            needsUpload = false
        }

        guard let texture, let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
        pass.colorAttachments[0].loadAction = .dontCare
        guard let command = renderer.queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return fallBack() }
        command.label = "MacTern bitmap frame"
        encoder.setRenderPipelineState(renderer.pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        var forceOpaque: UInt32 = presentsOpaque ? 1 : 0
        encoder.setFragmentBytes(&forceOpaque, length: MemoryLayout<UInt32>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.present(drawable)
        command.addCompletedHandler { [weak self] buffer in
            let failure = buffer.status == .completed ? nil : buffer.error?.localizedDescription ?? "Metal command did not complete"
            Task { @MainActor in self?.completeFrame(failure: failure) }
        }
        inFlight = true
        command.commit()
    }

    private func completeFrame(failure: String?) {
        inFlight = false
        if let failure {
            Self.log.error("Metal frame failed: \(failure, privacy: .public)")
            fallBack()
            return
        }
        if !hasRenderedFrame {
            hasRenderedFrame = true
            Self.log.info("Frame rendered on \(self.renderer.device.name, privacy: .public)")
        }
        if needsUpload || redrawAfterCompletion { needsDisplay = true }
        redrawAfterCompletion = false
    }

    private func fallBack() {
        guard let onFailure else { return }
        self.onFailure = nil
        Task { @MainActor in onFailure() }
    }

    deinit { firstFrameCheck?.cancel() }

    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        struct X11Vertex {
            float4 position [[position]];
            float2 uv;
        };

        vertex X11Vertex frameVertex(uint id [[vertex_id]]) {
            const float2 coordinates[] = { float2(0, 0), float2(2, 0), float2(0, 2) };
            float2 uv = coordinates[id];
            return { float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv };
        }

        fragment float4 frameFragment(X11Vertex input [[stage_in]], texture2d<float> image [[texture(0)]],
                                      constant uint &forceOpaque [[buffer(0)]]) {
            constexpr sampler pixelSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
            // The fourth byte of an X11 pixel is padding.
            float4 pixel = image.sample(pixelSampler, input.uv);
            return float4(pixel.rgb, forceOpaque ? 1 : pixel.a);
        }
        """
}
