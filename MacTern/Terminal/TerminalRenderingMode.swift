import Combine
import OSLog
import SwiftTerm

@MainActor
protocol TerminalRenderingView: TerminalView {
    var renderingMode: RenderingMode { get set }
    var rendering: TerminalRendering { get }
}

extension TerminalRenderingView {
    func updateRenderer() {
        rendering.update(mode: renderingMode, terminal: self)
    }
}

@MainActor
final class TerminalRendering {
    private static let log = Logger(subsystem: "com.mactern.MacTern", category: "TerminalRendering")
    private var mode: RenderingMode = .software
    private var remaining: ArraySlice<GPUBackend> = []
    private var openGLView: OpenGLFrameView?
    private var metalStatusObserver: AnyCancellable?

    func update(mode: RenderingMode, terminal: TerminalView) {
        if self.mode != mode {
            self.mode = mode
            remaining = mode.candidates
            metalStatusObserver = nil
            try? terminal.setUseMetal(false)
            if openGLView != nil {
                terminal.setContentPresenter(nil)
                openGLView = nil
            }
        }
        startNextBackend(for: terminal)
    }

    private func startNextBackend(for terminal: TerminalView) {
        guard terminal.window != nil, !terminal.isUsingMetalRenderer, openGLView == nil else { return }
        while let backend = remaining.popFirst() {
            switch backend {
            case .metal:
                if startMetal(for: terminal) { return }
            case .openGL:
                if startOpenGL(for: terminal) { return }
            }
        }
    }

    private func startMetal(for terminal: TerminalView) -> Bool {
        guard GPUBackend.isMetalAvailable else { return false }
        do {
            try terminal.setUseMetal(true)
        } catch {
            Self.log.error("Terminal Metal initialization failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        metalStatusObserver = NotificationCenter.default.publisher(for: .terminalViewMetalRendererStatusDidChange,
                                                                    object: terminal).sink { [weak self, weak terminal] _ in
            guard let self, let terminal, terminal.metalRendererStatus.state == .fellBackToCoreGraphics else { return }
            metalStatusObserver = nil
            startNextBackend(for: terminal)
        }
        return true
    }

    private func startOpenGL(for terminal: TerminalView) -> Bool {
        guard let view = OpenGLFrameView(opaque: false) else { return false }
        openGLView = view
        view.onFailure = { [weak self, weak terminal, weak view] in
            guard let self, let terminal, let view, self.openGLView === view else { return }
            terminal.setContentPresenter(nil)
            self.openGLView = nil
            self.startNextBackend(for: terminal)
        }
        terminal.setContentPresenter(view) { [weak terminal, weak view] rect, draw in
            guard let terminal, let view else { return }
            view.presentBitmap(bounds: terminal.bounds, dirtyRect: rect, draw: draw)
        }
        return true
    }
}
