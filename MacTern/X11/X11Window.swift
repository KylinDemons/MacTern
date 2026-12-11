import AppKit
import CoreGraphics
import SwiftUI

@MainActor
final class X11Window: NSObject, NSWindowDelegate {
    private let id: UInt32
    private let hostName: String
    private let window: NSWindow
    private let surface = X11Surface()
    private(set) var info: X11Packet
    private weak var display: X11Display?
    private var applyingGeometry = false

    private var isPopup: Bool { info.flags & 1 != 0 }

    init(info: X11Packet, hostName: String, display: X11Display, preferences: AppPreferences) {
        id = info.id
        self.info = info
        self.hostName = hostName
        self.display = display
        let size = NSSize(width: info.width, height: info.height)
        let rect = NSRect(origin: .zero, size: size)
        if info.flags & 1 != 0 {
            let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.hasShadow = true
            panel.hidesOnDeactivate = true
            window = panel
        } else {
            window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
            window.contentMinSize = NSSize(width: 100, height: 70)
            window.contentMaxSize = NSSize(width: 2560, height: 1600)
            window.toolbarStyle = .unifiedCompact
        }
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        surface.setRenderingMode(preferences.x11RenderingMode)
        window.contentView = NSHostingView(rootView: X11WindowContent(surface: surface, title: title,
                                                                     preferences: preferences))
        surface.send = { [weak self] input, x, y, detail, down in
            guard let self else { return }
            self.display?.send(input, to: self.id, x: x, y: y, detail: detail, down: down)
        }
        updateTitle()
    }

    func show(parent: X11Window?) {
        if isPopup {
            placePopup(above: parent)
            window.orderFront(nil)
        } else {
            window.center()
            if let parent { parent.window.addChildWindow(window, ordered: .above) }
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(surface)
        }
    }

    func update(_ info: X11Packet, parent: X11Window?) {
        let changedSize = info.width != self.info.width || info.height != self.info.height
        self.info = info
        updateTitle()
        if changedSize {
            applyingGeometry = true
            window.setContentSize(NSSize(width: info.width, height: info.height))
            applyingGeometry = false
        }
        if isPopup {
            placePopup(above: parent)
        }
    }

    func present(_ frame: X11Packet) {
        guard (1...4096).contains(frame.width), (1...4096).contains(frame.height),
              frame.data.count == frame.width * frame.height * 4 else { return }
        surface.present(frame)
    }

    func closeFromDisplay() {
        window.delegate = nil
        window.parent?.removeChildWindow(window)
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        display?.send(.close, to: id)
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        display?.send(.focus, to: id)
        window.makeFirstResponder(surface)
    }

    func windowDidResignKey(_ notification: Notification) {
        surface.clearInput()
    }

    func windowDidResize(_ notification: Notification) {
        guard !applyingGeometry, !isPopup, let bounds = window.contentView?.bounds else { return }
        display?.send(.resize, to: id, x: Int(bounds.width.rounded()), y: Int(bounds.height.rounded()))
    }

    private var title: String {
        let clientTitle = String(decoding: info.data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clientTitle.isEmpty ? String(localized: "Remote X11 Window") : clientTitle
    }

    private func updateTitle() {
        window.title = title
        window.subtitle = isPopup ? "" : hostName
        surface.setAccessibilityLabel(title)
    }

    private func placePopup(above parent: X11Window?) {
        guard let parent, let host = parent.window.contentView else {
            if !window.isVisible { window.center() }
            return
        }
        if window.parent !== parent.window {
            window.parent?.removeChildWindow(window)
            parent.window.addChildWindow(window, ordered: .above)
        }
        let point = NSPoint(x: Double(info.x - parent.info.x),
                            y: host.bounds.height - Double(info.y - parent.info.y) - Double(info.height))
        let inWindow = host.convert(point, to: nil)
        let screenPoint = parent.window.convertPoint(toScreen: inWindow)
        window.setFrameOrigin(screenPoint)
    }
}

private struct X11WindowContent: View {
    let surface: X11Surface
    let title: String
    let preferences: AppPreferences

    var body: some View {
        X11SurfaceView(surface: surface, renderingMode: preferences.x11RenderingMode)
            .accessibilityLabel(Text(verbatim: title))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct X11SurfaceView: NSViewRepresentable {
    let surface: X11Surface
    let renderingMode: RenderingMode

    func makeNSView(context: Context) -> X11Surface { surface }
    func updateNSView(_ nsView: X11Surface, context: Context) {
        nsView.setRenderingMode(renderingMode)
    }
}

@MainActor
protocol X11FramePresenting: NSView {
    var onFailure: (() -> Void)? { get set }
    func present(_ frame: X11Packet)
}

extension MetalFrameView: X11FramePresenting {
    func present(_ frame: X11Packet) {
        present(frame.data, width: frame.width, height: frame.height)
    }
}

extension OpenGLFrameView: X11FramePresenting {
    func present(_ frame: X11Packet) {
        present(frame.data, width: frame.width, height: frame.height)
    }
}

@MainActor
private final class X11Surface: NSView {
    var send: ((X11Display.Input, Int, Int, Int, Bool) -> Void)?
    private var image: CGImage?
    private var latestFrame: X11Packet?
    private var renderingMode = RenderingMode.software
    private var remaining: ArraySlice<GPUBackend> = []
    private var gpuView: (any X11FramePresenting)?
    private var tracking: NSTrackingArea?
    private var modifiers: [UInt16: Bool] = [:]
    private var mouseButtons: Set<Int> = []

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        window?.acceptsMouseMovedEvents = true
        if let frame = latestFrame, gpuView == nil { redraw(frame) }
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    func setRenderingMode(_ mode: RenderingMode) {
        guard renderingMode != mode else { return }
        renderingMode = mode
        remaining = mode.candidates
        removeGPUView()
        if let latestFrame { redraw(latestFrame) }
    }

    func present(_ frame: X11Packet) {
        latestFrame = frame
        redraw(frame)
    }

    private func installNextGPUView() {
        guard window != nil else { return }
        while let backend = remaining.popFirst() {
            let candidate: (any X11FramePresenting)?
            switch backend {
            case .metal: candidate = MetalFrameView.make()
            case .openGL: candidate = OpenGLFrameView(opaque: true)
            }
            guard let view = candidate else { continue }
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            view.onFailure = { [weak self, weak view] in
                guard let self, let view, self.gpuView === view, let frame = self.latestFrame else { return }
                self.removeGPUView()
                self.redraw(frame)
            }
            gpuView = view
            image = nil
            needsDisplay = true
            addSubview(view)
            return
        }
    }

    private func removeGPUView() {
        gpuView?.onFailure = nil
        gpuView?.removeFromSuperview()
        gpuView = nil
    }

    private func redraw(_ frame: X11Packet) {
        if gpuView == nil { installNextGPUView() }
        if let gpuView {
            gpuView.present(frame)
        } else {
            presentInSoftware(frame)
        }
    }

    private func presentInSoftware(_ frame: X11Packet) {
        guard let pixels = CGDataProvider(data: frame.data as CFData),
              let image = CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: frame.width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                                  provider: pixels, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return }
        self.image = image
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: bounds)
        context.restoreGState()
    }

    func clearInput() {
        modifiers.removeAll()
        mouseButtons.removeAll()
        send?(.clearInput, 0, 0, 0, false)
    }

    override func mouseDown(with event: NSEvent) { mouseButton(event, button: 1, down: true) }
    override func mouseUp(with event: NSEvent) { mouseButton(event, button: 1, down: false) }
    override func rightMouseDown(with event: NSEvent) { mouseButton(event, button: 3, down: true) }
    override func rightMouseUp(with event: NSEvent) { mouseButton(event, button: 3, down: false) }
    override func otherMouseDown(with event: NSEvent) { mouseButton(event, button: 2, down: true) }
    override func otherMouseUp(with event: NSEvent) { mouseButton(event, button: 2, down: false) }
    override func mouseMoved(with event: NSEvent) { movePointer(event) }
    override func mouseDragged(with event: NSEvent) { movePointer(event) }
    override func rightMouseDragged(with event: NSEvent) { movePointer(event) }
    override func otherMouseDragged(with event: NSEvent) { movePointer(event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        let horizontal = event.scrollingDeltaX
        guard delta != 0 || horizontal != 0 else { return }
        let vertical = abs(delta) >= abs(horizontal)
        let amount = vertical ? delta : horizontal
        let button = vertical ? (amount > 0 ? 4 : 5) : (amount > 0 ? 6 : 7)
        let steps = event.hasPreciseScrollingDeltas ? 1 : max(1, min(8, Int(abs(amount))))
        let (x, y) = pointer(event)
        for _ in 0..<steps {
            send?(.button, x, y, button, true)
            send?(.button, x, y, button, false)
        }
    }

    override func keyDown(with event: NSEvent) { key(event, down: true) }
    override func keyUp(with event: NSEvent) { key(event, down: false) }

    override func flagsChanged(with event: NSEvent) {
        guard let (flag, key) = Self.modifierKeys[event.keyCode] else { return }
        let isDown = event.modifierFlags.contains(flag) && !(modifiers[event.keyCode] ?? false)
        modifiers[event.keyCode] = isDown
        send?(.key, 0, 0, key, isDown)
    }

    private func mouseButton(_ event: NSEvent, button: Int, down: Bool) {
        if down {
            if window?.isKeyWindow == true { window?.makeFirstResponder(self) }
            mouseButtons.insert(button)
        } else {
            guard mouseButtons.remove(button) != nil else { return }
        }
        let (x, y) = pointer(event)
        send?(.button, x, y, button, down)
    }

    private func movePointer(_ event: NSEvent) {
        let (x, y) = pointer(event)
        send?(.motion, x, y, 0, false)
    }

    private func pointer(_ event: NSEvent) -> (Int, Int) {
        let point = convert(event.locationInWindow, from: nil)
        let width = max(bounds.width, 1)
        let height = max(bounds.height, 1)
        let pixelWidth = latestFrame.map { CGFloat($0.width) } ?? width
        let pixelHeight = latestFrame.map { CGFloat($0.height) } ?? height
        return (Int(point.x * pixelWidth / width), Int(point.y * pixelHeight / height))
    }

    private func key(_ event: NSEvent, down: Bool) {
        guard let key = Self.keyCodes[event.keyCode] else { return }
        if down && event.isARepeat { send?(.key, 0, 0, key, false) }
        send?(.key, 0, 0, key, down)
    }

    // macOS virtual key codes to the X.Org evdev key map used by the bundled display.
    private static let keyCodes: [UInt16: Int] = [
        0: 38, 1: 39, 2: 40, 3: 41, 4: 43, 5: 42, 6: 52, 7: 53, 8: 54, 9: 55, 10: 94,
        11: 56, 12: 24, 13: 25, 14: 26, 15: 27, 16: 29, 17: 28, 18: 10, 19: 11, 20: 12,
        21: 13, 22: 15, 23: 14, 24: 21, 25: 18, 26: 16, 27: 20, 28: 17, 29: 19, 30: 35,
        31: 32, 32: 30, 33: 34, 34: 31, 35: 33, 36: 36, 37: 46, 38: 44, 39: 48, 40: 45,
        41: 47, 42: 51, 43: 59, 44: 61, 45: 57, 46: 58, 47: 60, 48: 23, 49: 65, 50: 49,
        51: 22, 53: 9, 65: 91, 67: 63, 69: 86, 71: 77, 75: 106, 76: 104, 78: 82, 81: 125,
        82: 90, 83: 87, 84: 88, 85: 89, 86: 83, 87: 84, 88: 85, 89: 79, 91: 80, 92: 81,
        96: 71, 97: 72, 98: 73, 99: 69, 100: 74, 101: 75, 103: 95, 109: 76, 111: 96, 115: 110,
        116: 112, 117: 119, 118: 70, 119: 115, 120: 68, 121: 117, 122: 67,
        123: 113, 124: 114, 125: 116, 126: 111
    ]

    private static let modifierKeys: [UInt16: (NSEvent.ModifierFlags, Int)] = [
        54: (.command, 134), 55: (.command, 133), 56: (.shift, 50), 57: (.capsLock, 66),
        58: (.option, 64), 59: (.control, 37), 60: (.shift, 62), 61: (.option, 108), 62: (.control, 105)
    ]
}
