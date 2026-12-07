import AppKit
import MetalKit
import OSLog

@MainActor
final class X11MetalView: MTKView, MTKViewDelegate, X11FramePresenting {
    private struct Renderer {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
    }

    private static let log = Logger(subsystem: "com.mactern.MacTern", category: "X11Metal")
    private static let renderer: Renderer? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: shader, options: nil)
            guard let vertex = library.makeFunction(name: "x11Vertex"),
                  let fragment = library.makeFunction(name: "x11Fragment") else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "MacTern X11 display"
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            return Renderer(device: device, queue: queue, pipeline: try device.makeRenderPipelineState(descriptor: descriptor))
        } catch {
            log.error("Could not initialize X11 Metal: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }()

    private let renderer: Renderer
    private var latestFrame: X11Packet?
    private var texture: MTLTexture?
    private var needsUpload = false
    private var inFlight = false
    private var redrawAfterCompletion = false
    private var hasRenderedFrame = false
    private var firstFrameCheck: Task<Void, Never>?
    var onFailure: (() -> Void)?

    static func make() -> X11MetalView? {
        renderer.map { X11MetalView(renderer: $0) }
    }

    private init(renderer: Renderer) {
        self.renderer = renderer
        super.init(frame: .zero, device: renderer.device)
        colorPixelFormat = .bgra8Unorm
        isPaused = true
        enableSetNeedsDisplay = true
        delegate = self
    }

    required init(coder: NSCoder) {
        fatalError("X11MetalView is created programmatically")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func present(_ frame: X11Packet) {
        latestFrame = frame
        needsUpload = true
        needsDisplay = true
        guard firstFrameCheck == nil, !hasRenderedFrame else { return }
        firstFrameCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            firstFrameCheck = nil
            guard !hasRenderedFrame, let window, window.occlusionState.contains(.visible),
                  !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
            Self.log.error("X11 Metal did not render its first frame")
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
        command.label = "MacTern X11 frame"
        encoder.setRenderPipelineState(renderer.pipeline)
        encoder.setFragmentTexture(texture, index: 0)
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
            Self.log.error("X11 Metal frame failed: \(failure, privacy: .public)")
            fallBack()
            return
        }
        if !hasRenderedFrame {
            hasRenderedFrame = true
            Self.log.info("X11 frame rendered on \(self.renderer.device.name, privacy: .public)")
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

        vertex X11Vertex x11Vertex(uint id [[vertex_id]]) {
            const float2 coordinates[] = { float2(0, 0), float2(2, 0), float2(0, 2) };
            float2 uv = coordinates[id];
            return { float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv };
        }

        fragment float4 x11Fragment(X11Vertex input [[stage_in]], texture2d<float> image [[texture(0)]]) {
            constexpr sampler pixelSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
            // The fourth byte of an X11 pixel is padding.
            return float4(image.sample(pixelSampler, input.uv).rgb, 1);
        }
        """
}
